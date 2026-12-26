import CoreAudio
import XCTest
@testable import DisplaysFeature

final class AppVolumeGainTests: XCTestCase {
    func testGainCurveMuteAndLimits() {
        XCTAssertEqual(AppVolume(level: 1).gain, 1); XCTAssertEqual(AppVolume(level: 0.5).gain, 0.25)
        XCTAssertEqual(AppVolume(level: 0).gain, 0); XCTAssertEqual(AppVolume(level: 0.8, muted: true).gain, 0)
        XCTAssertEqual(AppVolume(level: 5).gain, 1, "an app is never made louder than it plays")
        XCTAssertEqual(AppVolume(level: -1).gain, 0); XCTAssertEqual(AppVolume(level: .nan).gain, 1)
        XCTAssertTrue(AppVolume.normal.isNormal); XCTAssertFalse(AppVolume(level: 1, muted: true).isNormal)
        let steps = stride(from: 0.0, through: 1, by: 0.05).map { AppVolume(level: $0).gain }
        XCTAssertEqual(steps, steps.sorted())
    }

    /// Runs one buffer through the replay as the audio thread would.
    private func render(_ state: ReplayState, input: [Float], inputChannels: Int = 2, outputChannels: [Int], skipFirst: Bool = false) -> [[Float]] {
        let frames = input.count / inputChannels
        let ins = AudioBufferList.allocate(maximumBuffers: skipFirst ? 2 : 1), outs = AudioBufferList.allocate(maximumBuffers: outputChannels.count)
        var memory: [UnsafeMutablePointer<Float>] = []
        func buffer(_ values: [Float], _ channels: Int) -> AudioBuffer {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: values.count); p.initialize(from: values, count: values.count); memory.append(p)
            return .init(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(values.count * 4), mData: p)
        }
        defer { memory.forEach { $0.deallocate() }; free(ins.unsafeMutablePointer); free(outs.unsafeMutablePointer) }
        if skipFirst { ins[0] = buffer([Float](repeating: 9, count: frames), 1) }
        ins[skipFirst ? 1 : 0] = buffer(input, inputChannels)
        for (i, channels) in outputChannels.enumerated() { outs[i] = buffer([Float](repeating: 5, count: frames * channels), channels) }
        state.render(ins.unsafePointer, outs.unsafeMutablePointer)
        return outs.map { Array(UnsafeBufferPointer(start: $0.mData!.assumingMemoryBound(to: Float.self), count: Int($0.mDataByteSize) / 4)) }
    }
    func testReplayScalesStereoForEveryOutputLayout() {
        func state() -> ReplayState { .init(gain: 0.5, sampleRate: 48_000, firstBuffer: 0) }
        let input: [Float] = [1, -1, 0.5, 0.25]
        XCTAssertEqual(render(state(), input: input, outputChannels: [2]), [[0.5, -0.5, 0.25, 0.125]])
        XCTAssertEqual(render(state(), input: input, outputChannels: [1, 1]), [[0.5, 0.25], [-0.5, 0.125]])
        XCTAssertEqual(render(state(), input: input, outputChannels: [1]), [[0, 0.1875]])
        XCTAssertEqual(render(state(), input: input, outputChannels: [4]), [[0.5, -0.5, 0, 0, 0.25, 0.125, 0, 0]])
    }
    func testReplaySkipsTheDevicesOwnMicrophone() {
        let state = ReplayState(gain: 1, sampleRate: 48_000, firstBuffer: 1)
        XCTAssertEqual(render(state, input: [0.1, 0.2], outputChannels: [2], skipFirst: true), [[0.1, 0.2]])
    }
    func testGainGlidesToItsTargetWithoutAJump() {
        let state = ReplayState(gain: 1, sampleRate: 48_000, firstBuffer: 0)
        state.setGain(0)
        let out = render(state, input: [Float](repeating: 1, count: 48_000 * 2), outputChannels: [2])[0]
        XCTAssertGreaterThan(out[0], 0.99); XCTAssertLessThan(abs(out.last!), 0.001)
        XCTAssertTrue(zip(out, out.dropFirst(2)).allSatisfy { $0 - $1 < 0.01 && $0 >= $1 })
    }
    func testCyclesCountAlwaysAndSoundOnlyWhenHeard() {
        let state = ReplayState(gain: 0, sampleRate: 48_000, firstBuffer: 0)
        _ = render(state, input: [0, 0], outputChannels: [2])
        XCTAssertEqual(state.read().cycles, 1); XCTAssertFalse(state.read().heard)
        _ = render(state, input: [0.2, 0], outputChannels: [2])
        XCTAssertEqual(state.read().cycles, 2); XCTAssertTrue(state.read().heard, "a muted app still counts as heard")
    }
}

final class TapPlanTests: XCTestCase {
    private func request(_ id: String, _ processes: [UInt32], output: String = "speakers", rate: Double = 48_000) -> TapRequest {
        .init(app: id, processes: processes, outputUID: output, outputRate: rate)
    }
    func testOnlyChangedRunningAppsAreTapped() {
        let snapshot = Fixture.snapshot([Fixture.app("music", [1]), Fixture.app("browser", [2, 3])])
        XCTAssertEqual(TapPlan.steps(wanted: [:], live: [:], snapshot: snapshot), [])
        XCTAssertEqual(TapPlan.steps(wanted: ["music": .init(level: 0.5), "gone": .init(level: 0.5), "browser": .normal], live: [:], snapshot: snapshot),
                       [.build(request("music", [1]), 0.25)])
    }
    func testAVolumeChangeKeepsTheTapAndAnythingElseReplacesIt() {
        let wanted = ["music": AppVolume(level: 0.5)], live = ["music": request("music", [1])]
        XCTAssertEqual(TapPlan.steps(wanted: wanted, live: live, snapshot: Fixture.snapshot([Fixture.app("music", [1])])), [.gain("music", 0.25)])
        XCTAssertEqual(TapPlan.steps(wanted: wanted, live: live, snapshot: Fixture.snapshot([Fixture.app("music", [1, 4])])), [.build(request("music", [1, 4]), 0.25)])
        XCTAssertEqual(TapPlan.steps(wanted: wanted, live: live, snapshot: Fixture.snapshot([Fixture.app("music", [1])], output: 11)),
                       [.build(request("music", [1], output: "headphones"), 0.25)])
        XCTAssertEqual(TapPlan.steps(wanted: wanted, live: live, snapshot: Fixture.snapshot([Fixture.app("music", [1])], rate: 44_100)),
                       [.build(request("music", [1], rate: 44_100), 0.25)])
    }
    func testResetGoneAppAndLostOutputAllStopTheTap() {
        let live = ["music": request("music", [1])], half = ["music": AppVolume(level: 0.5)]
        XCTAssertEqual(TapPlan.steps(wanted: [:], live: live, snapshot: Fixture.snapshot([Fixture.app("music", [1])])), [.stop("music")])
        XCTAssertEqual(TapPlan.steps(wanted: half, live: live, snapshot: Fixture.snapshot([])), [.stop("music")])
        XCTAssertEqual(TapPlan.steps(wanted: half, live: live, snapshot: Fixture.snapshot([Fixture.app("music", [1])], output: nil)), [.stop("music")])
    }
    func testStallNeedsAPlayingAppAndTime() {
        var watch = StallWatch(limit: 3)
        XCTAssertFalse(watch.stalled("a", cycles: 5, playing: true, now: 0)); XCTAssertFalse(watch.stalled("a", cycles: 5, playing: true, now: 2))
        XCTAssertTrue(watch.stalled("a", cycles: 5, playing: true, now: 3))
        XCTAssertFalse(watch.stalled("a", cycles: 6, playing: true, now: 9), "it moved")
        XCTAssertFalse(watch.stalled("a", cycles: 6, playing: false, now: 20), "a paused app may stand still")
        XCTAssertFalse(watch.stalled("a", cycles: 6, playing: true, now: 21))
    }
}
