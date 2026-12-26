import CoreAudio
import Foundation
import os

// The tap, the private output device around it and the replay follow Mixbar (MIT, © 2026 Murmur contributors),
// which builds on Fader (MIT, © 2026 pantafive) and MacMixer (MIT, © 2026 burghr). See THIRD_PARTY_LICENSES.

struct TapFailure: Error, Equatable { let step: String; let status: OSStatus }

/// The numbers the audio thread shares with the app. The audio thread only ever tries the lock.
final class ReplayState: @unchecked Sendable {
    private let lock: UnsafeMutablePointer<os_unfair_lock_s>
    private var target: Float
    private var cycles: UInt64 = 0
    private var heard = false
    // Audio thread only.
    private var gain: Float
    private var lastTarget: Float
    private let ramp: Float
    private let firstBuffer: Int

    /// `firstBuffer` skips the microphone buffers a device with both directions puts before the tap.
    init(gain: Float, sampleRate: Double, firstBuffer: Int) {
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock_s())
        target = gain; self.gain = gain; lastTarget = gain
        ramp = Self.ramp(sampleRate: sampleRate)
        self.firstBuffer = firstBuffer
    }
    deinit { lock.deinitialize(count: 1); lock.deallocate() }

    /// The share of the remaining distance covered per frame: a 25 ms glide, so that changes do not click.
    static func ramp(sampleRate: Double) -> Float { sampleRate > 0 ? 1 - exp(-1 / Float(sampleRate * 0.025)) : 1 }

    func setGain(_ value: Float) {
        os_unfair_lock_lock(lock); target = min(1, max(0, value)); os_unfair_lock_unlock(lock)
    }
    func read() -> (cycles: UInt64, heard: Bool) {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return (cycles, heard)
    }

    /// Runs on the audio thread: no allocation, no waiting, no logging.
    func render(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>) {
        let outputs = UnsafeMutableAudioBufferListPointer(output)
        var channels = 0
        for buffer in outputs {
            channels += Int(buffer.mNumberChannels)
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        if os_unfair_lock_trylock(lock) { lastTarget = target; cycles &+= 1; os_unfair_lock_unlock(lock) }
        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard channels > 0, firstBuffer < inputs.count, let data = inputs[firstBuffer].mData, inputs[firstBuffer].mNumberChannels > 0 else { return }
        let samples = data.assumingMemoryBound(to: Float.self), width = Int(inputs[firstBuffer].mNumberChannels)
        let frames = Int(inputs[firstBuffer].mDataByteSize) / MemoryLayout<Float>.size / width
        var peak: Float = 0
        for frame in 0..<frames {
            gain += (lastTarget - gain) * ramp
            let left = samples[frame * width], right = width > 1 ? samples[frame * width + 1] : left
            peak = max(peak, abs(left), abs(right))
            var first = 0
            for buffer in outputs {
                let count = Int(buffer.mNumberChannels)
                defer { first += count }
                guard count > 0, let out = buffer.mData, (frame + 1) * count * MemoryLayout<Float>.size <= Int(buffer.mDataByteSize) else { continue }
                let target = out.assumingMemoryBound(to: Float.self)
                // Stereo goes to the first two channels; a single-channel device gets both sides mixed.
                if channels == 1 { target[frame] = (left + right) * 0.5 * gain; continue }
                if first == 0 { target[frame * count] = left * gain }
                if first <= 1, 1 < first + count { target[frame * count + 1 - first] = right * gain }
            }
        }
        if abs(gain - lastTarget) < 0.000_001 { gain = lastTarget }
        if peak > 0.000_001, os_unfair_lock_trylock(lock) { heard = true; os_unfair_lock_unlock(lock) }
    }
}

/// Lives on the bench's queue. The app is silenced only while this object reads its sound, so macOS restores
/// the app by itself if Thermo quits or crashes.
@available(macOS 14.4, *)
final class ProcessTap: AppTap {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private var state: ReplayState?

    init(_ request: TapRequest, gain: Float) throws {
        do { try open(request, gain: gain) } catch { stop(); throw error }
    }
    deinit { stop() }

    func setGain(_ gain: Float) { state?.setGain(gain) }
    var renderedCycles: UInt64 { state?.read().cycles ?? 0 }
    var heardSound: Bool { state?.read().heard ?? false }

    private func check(_ status: OSStatus, _ step: String) throws { if status != noErr { throw TapFailure(step: step, status: status) } }

    private func open(_ request: TapRequest, gain: Float) throws {
        let description = CATapDescription(stereoMixdownOfProcesses: request.processes)
        description.uuid = UUID()
        description.name = "Thermo app volume"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(description, &tap), "tap")
        let settings: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Thermo app volume",
            kAudioAggregateDeviceUIDKey: TapRequest.devicePrefix + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: request.outputUID,
            kAudioAggregateDeviceClockDeviceKey: request.outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: request.outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]],
        ]
        try check(AudioHardwareCreateAggregateDevice(settings as CFDictionary, &device), "device")
        let output = HAL.value(device, kAudioDevicePropertyStreamFormat, kAudioObjectPropertyScopeOutput, initial: AudioStreamBasicDescription())
        let input = HAL.value(tap, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
        guard let output, let input, output.mSampleRate > 0, Self.isFloat(output), Self.isFloat(input),
              input.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0 else { throw TapFailure(step: "format", status: kAudioDeviceUnsupportedFormatError) }
        let state = ReplayState(gain: gain, sampleRate: output.mSampleRate, firstBuffer: max(0, Self.inputBuffers(device) - 1))
        self.state = state
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, input, _, output, _ in state.render(input, output) }, "replay")
        try check(AudioDeviceStart(device, proc), "start")
    }

    func stop() {
        // Every step runs whatever the others return: any one of them ends the silencing.
        if device != kAudioObjectUnknown {
            if let proc { AudioDeviceStop(device, proc); AudioDeviceDestroyIOProcID(device, proc) }
            AudioHardwareDestroyAggregateDevice(device)
        }
        proc = nil; device = AudioObjectID(kAudioObjectUnknown)
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        tap = AudioObjectID(kAudioObjectUnknown)
    }

    private static func isFloat(_ f: AudioStreamBasicDescription) -> Bool {
        f.mFormatID == kAudioFormatLinearPCM && f.mFormatFlags & kAudioFormatFlagIsFloat != 0 && f.mBitsPerChannel == 32
    }
    private static func inputBuffers(_ device: AudioObjectID) -> Int {
        var a = HAL.address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let memory = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { memory.deallocate() }
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, memory) == noErr else { return 0 }
        return Int(memory.assumingMemoryBound(to: AudioBufferList.self).pointee.mNumberBuffers)
    }
}
