import XCTest
@testable import CleanKit

final class OverviewHistoryTests: XCTestCase {
    func file() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jsonl")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    func overview(free: Int64, downloads: Int64, apps: Int64) -> SpaceOverview {
        let child = SpaceOverview.Entry(id: "dl", title: "Downloads", path: "/Users/x/Downloads", bytes: downloads, children: [], note: nil, complete: true)
        let home = SpaceOverview.Entry(id: "home", title: "Other folders in your home", path: nil, bytes: downloads + 5_000_000_000, children: [child], note: nil, complete: true)
        let a = SpaceOverview.Entry(id: "apps", title: "Applications", path: "/Applications", bytes: apps, children: [], note: nil, complete: true)
        return SpaceOverview(capacity: 1_000_000_000_000, free: free, purgeable: 0, entries: [home, a], duration: 1)
    }

    func testListsTheFolderThatGrewSinceAMeasurementHalfADayOld() throws {
        let url = file(); let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNil(OverviewHistory.record(overview(free: 30_000_000_000, downloads: 52_000_000_000, apps: 60_000_000_000), at: t0, to: url), "nothing to compare with yet")
        XCTAssertNil(OverviewHistory.record(overview(free: 25_000_000_000, downloads: 57_000_000_000, apps: 60_000_000_000), at: t0 + 3_600 * 2, to: url),
                     "two hours is too soon to call it growth")
        let growth = try XCTUnwrap(OverviewHistory.record(overview(free: 3_000_000_000, downloads: 74_000_000_000, apps: 60_500_000_000), at: t0 + 86_400, to: url))
        XCTAssertEqual(growth.items.map(\.path), ["/Users/x/Downloads"], "the folder explains it; the heading and sub-1 GB changes are left out")
        XCTAssertEqual(growth.items.first?.changeBytes, 22_000_000_000, "compared with the snapshot closest to a day old")
        XCTAssertEqual(growth.freeDropBytes, 27_000_000_000)
        XCTAssertEqual(growth.since, t0)
    }

    func testKeepsOneSnapshotPerHourAndDropsOldOnes() {
        let url = file(); let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        OverviewHistory.record(overview(free: 1, downloads: 1, apps: 1), at: t0, to: url)
        OverviewHistory.record(overview(free: 1, downloads: 1, apps: 1), at: t0 + 600, to: url)
        XCTAssertEqual(OverviewHistory.read(url).count, 1)
        OverviewHistory.record(overview(free: 1, downloads: 1, apps: 1), at: t0 + 33 * 86_400, to: url)
        XCTAssertEqual(OverviewHistory.read(url).map(\.at), [t0 + 33 * 86_400])
    }

    func testComparisonDoesNotSubstituteAShorterWindow() {
        let url = file()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = overview(free: 10, downloads: 100, apps: 200)
        OverviewHistory.record(old, at: now - 30 * 86400, to: url)
        OverviewHistory.record(old, at: now - 86400, to: url)
        var current = overview(free: 5, downloads: 2_000_000_100, apps: 200)
        current.sizeVersion = 1
        XCTAssertEqual(OverviewHistory.comparison(current, at: now, days: 30, url: url)?.since, now - 30 * 86400)
        XCTAssertNil(OverviewHistory.comparison(current, at: now, days: 7, url: url))
        XCTAssertEqual(OverviewHistory.comparison(current, at: now, days: 1, url: url)?.since, now - 86400)
        current.cancelled = true
        XCTAssertNil(OverviewHistory.comparison(current, at: now, days: 1, url: url))
    }

    func testStoppedMeasurementsAreNotRecorded() {
        let url = file()
        var o = overview(free: 1, downloads: 1, apps: 1); o.cancelled = true; o.sizeVersion = 1
        o.noteGrowth(history: url)
        XCTAssertTrue(OverviewHistory.read(url).isEmpty)
    }
    func testFinishedMeasurementWithUnreadableSystemFoldersStillRecordsItsMeasuredFolders() throws {
        let url = file()
        var o = overview(free: 1, downloads: 7_000_000_000, apps: 1); o.sizeVersion = 1
        o.incompleteLocations = ["/System/Volumes/Data/private/var/db"]
        o.entries.append(SpaceOverview.Entry(id: "trash", title: "Trash", path: nil, bytes: 0, children: [], note: nil, complete: false, sizeState: .unavailable))
        o.noteGrowth(history: url)
        let saved = try XCTUnwrap(OverviewHistory.read(url).first)
        XCTAssertEqual(saved.sizes["/Users/x/Downloads"], 7_000_000_000)
        XCTAssertNil(saved.sizes["#trash"], "an unreadable heading is not compared")
    }
}
