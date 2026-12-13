import XCTest
@testable import ShiftCore

@MainActor
final class TaskIDMapTests: XCTestCase {
    func testEveryTaskIDIsMappedInAndBackOut() {
        let map = TaskIDMap()
        let project = UUID(), target = UUID(), plan = UUID()
        var snapshot = RemoteSnapshot()
        var task = TaskItem(id: 3001, projectID: project, title: "A", agent: .claudeCode, branch: "b", worktreePath: "/w")
        task.createdBy = 3000
        snapshot.tasks = [task]
        snapshot.pullRequests = [3001: PullRequest(number: 1, url: URL(string: "https://x")!, state: .open, headRefName: "b", headRefOid: "c")]
        snapshot.builds = [BuildKey(taskID: 3001, targetID: target): .building]
        var schedule = Schedule(projectID: project, title: "S", prompt: "p", baseBranch: "main", agent: .claudeCode, permissions: .auto,
                                timing: ScheduleTiming(start: Date()), runs: [ScheduleRun(due: nil, taskID: 3001, outcome: .review)])
        schedule.createdBy = 3001
        snapshot.schedules = [schedule]
        var newPlan = Plan(projectID: project, title: "P", path: "/p.md")
        newPlan.createdBy = 3001
        snapshot.plans = [newPlan]

        let local = map.local(3001)
        XCTAssertLessThan(local, -(1 << 57))
        guard case .snapshot(let mapped) = map.mapIn(.snapshot(snapshot)) else { return XCTFail() }
        XCTAssertEqual(mapped.tasks[0].id, local)
        XCTAssertEqual(mapped.tasks[0].createdBy, map.local(3000))
        XCTAssertEqual(mapped.tasks[0].number, 3001)
        XCTAssertEqual(mapped.pullRequests.keys.first, local)
        XCTAssertEqual(mapped.builds.keys.first?.taskID, local)
        XCTAssertEqual(mapped.schedules?[0].createdBy, local)
        XCTAssertEqual(mapped.schedules?[0].runs[0].taskID, local)
        XCTAssertEqual(mapped.plans?[0].createdBy, local)

        XCTAssertEqual(map.mapIn(.task(task)), .task(mapped.tasks[0]))
        XCTAssertEqual(map.mapIn(.taskRemoved(3001)), .taskRemoved(local))
        XCTAssertEqual(map.mapIn(.pullRequest(taskID: 3001, nil)), .pullRequest(taskID: local, nil))
        XCTAssertEqual(map.mapIn(.build(BuildKey(taskID: 3001, targetID: target), nil)), .build(BuildKey(taskID: local, targetID: target), nil))
        XCTAssertEqual(map.mapIn(.log(.task(3001), offset: 0, data: Data())), .log(.task(local), offset: 0, data: Data()))
        XCTAssertEqual(map.mapIn(.reply(id: 1, result: .taskID(3001), error: nil)), .reply(id: 1, result: .taskID(local), error: nil))
        XCTAssertEqual(map.mapIn(.reply(id: 1, result: .taskIDs([3001]), error: nil)), .reply(id: 1, result: .taskIDs([local]), error: nil))

        let commands: [RemoteCommand] = [
            .sendPrompt(taskID: 3001, text: "t", attachments: []), .answerApproval(taskID: 3001, allow: true), .stop(taskID: 3001),
            .resume(taskID: 3001), .rename(taskID: 3001, title: "x"), .merge(taskID: 3001), .delete(taskID: 3001), .archive(taskID: 3001),
            .addTags(taskID: 3001, tags: "a"), .removeTag(taskID: 3001, tag: "a"), .resolveConflict(taskID: 3001),
            .conflictedFiles(taskID: 3001), .pushBranch(taskID: 3001), .pullRequestURL(taskID: 3001), .loadChanges(taskID: 3001),
            .loadDiff(taskID: 3001), .restartServer(taskID: 3001), .serverLog(taskID: 3001), .build(taskID: 3001, target: target),
            .buildLog(taskID: 3001, target: target), .changeBase(taskID: 3001, to: "dev"), .syncBase(taskID: 3001),
            .fixSyncConflict(taskID: 3001), .logBytes(log: .task(3001), before: nil, length: 1),
            .setAgent(taskID: 3001, agent: .codex), .setModel(taskID: 3001, model: "o"), .setPermissions(taskID: 3001, permissions: .auto),
            .setRestartsAfterLimit(taskID: 3001, restarts: true), .loadMergeDiff(taskID: 3001), .imageVersions(taskID: 3001, path: "a.png"),
        ]
        for command in commands {
            let local = command.mapTaskID(map.local)
            XCTAssertEqual(local.taskID, map.local(3001), "\(command)")
            XCTAssertEqual(map.mapOut(local), command)
        }
        // No task ID: left alone.
        XCTAssertEqual(map.mapOut(.stopPlan(planID: plan)), .stopPlan(planID: plan))
        XCTAssertEqual(map.mapOut(.logBytes(log: .chat(plan), before: nil, length: 1)), .logBytes(log: .chat(plan), before: nil, length: 1))
    }

    func testTwoMapsNeverShareAnIDAndKeepTheOrder() {
        let first = TaskIDMap(), second = TaskIDMap()
        XCTAssertNotEqual(first.local(3001), second.local(3001))
        XCTAssertLessThan(first.local(3001), first.local(3002))
        // Another map's ID isn't mapped back: it stays negative, which a Mac refuses.
        XCTAssertEqual(first.remote(second.local(3001)), second.local(3001))
        XCTAssertEqual(second.remote(second.local(3001)), 3001)
    }
}
