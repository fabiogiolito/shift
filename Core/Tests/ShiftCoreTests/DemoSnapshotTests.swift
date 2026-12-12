import XCTest
@testable import ShiftCore

/// The iPhone app's demo data, `iOS/Demo.json`. `SHIFT_WRITE_DEMO=1 swift test --filter DemoSnapshotTests` makes it again
/// from `AppModel.promo()`, with a pull request and a schedule added.
@MainActor
final class DemoSnapshotTests: XCTestCase {
    private let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../../iOS/Demo.json").standardizedFileURL

    func testDemoFile() throws {
        if ProcessInfo.processInfo.environment["SHIFT_WRITE_DEMO"] != nil { try write() }
        let data = try Data(contentsOf: file)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(NSHomeDirectory()), "Nothing from this Mac's home")
        let now = Date()
        let snapshot = try XCTUnwrap(RemoteSnapshot.demo(data, now: now))
        XCTAssertGreaterThan(snapshot.projects.count, 1)
        XCTAssertTrue(snapshot.tasks.contains { $0.status == .needsInput })
        XCTAssertFalse(snapshot.pullRequests.isEmpty)
        // Dates come back around now, not when the file was made.
        let started = try XCTUnwrap(snapshot.tasks.compactMap(\.workingSince).max())
        XCTAssertLessThan(abs(started.timeIntervalSince(now)), 3600)
    }

    private func write() throws {
        let model = AppModel.promo()
        var snapshot = RemoteServer.snapshot(of: model)
        let store = snapshot.projects[0]
        if let task = snapshot.tasks.first(where: { $0.id == 102 }) {
            snapshot.pullRequests[102] = PullRequest(number: 214, url: URL(string: "https://github.com/example/storefront/pull/214")!,
                                                     state: .open, headRefName: task.branch, headRefOid: "4f2c9e1", hasNewWork: false)
        }
        let monday = Calendar.current.date(byAdding: .day, value: 2, to: Date())!
        snapshot.schedules = [Schedule(projectID: store.id, title: "Update dependencies",
                                       prompt: "Update the dependencies, run the tests, and fix what breaks.", baseBranch: "main",
                                       agent: .claudeCode, permissions: .auto,
                                       timing: ScheduleTiming(start: monday, repeat: .init(.weekly, weekdays: [.monday])))]
        let json = String(decoding: snapshot.demoData(), as: UTF8.self)
            .replacingOccurrences(of: NSHomeDirectory(), with: "/Users/sam")
        try Data(json.utf8).write(to: file)
    }
}
