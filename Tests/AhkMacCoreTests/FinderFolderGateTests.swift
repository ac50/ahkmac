import XCTest
@testable import AhkMacCore

final class FinderFolderGateTests: XCTestCase {
    var g = FinderFolderGate()

    override func setUp() { g = FinderFolderGate() }

    func press(pid: Int32, at now: Double) -> FinderFolderGate.KeyDecision {
        g.onKeyDown(isAutorepeat: false, keyHeldSwallowed: false, frontIsFinder: false, pid: pid, now: now)
    }
    func start(pid: Int32, at now: Double) {
        _ = press(pid: pid, at: now)
        _ = g.onProbeResult(isDialog: true, pid: pid, now: now)
    }

    func testAutorepeat() {
        XCTAssertEqual(g.onKeyDown(isAutorepeat: true, keyHeldSwallowed: true, frontIsFinder: false, pid: 10, now: 0), .swallow)
        XCTAssertEqual(g.onKeyDown(isAutorepeat: true, keyHeldSwallowed: false, frontIsFinder: false, pid: 10, now: 0), .passThrough)
    }
    func testFinderFrontPasses() {
        XCTAssertEqual(g.onKeyDown(isAutorepeat: false, keyHeldSwallowed: false, frontIsFinder: true, pid: 10, now: 0), .passThrough)
    }
    func testFirstPressProbesThenStartsJob() {
        XCTAssertEqual(press(pid: 10, at: 0), .probe)
        XCTAssertEqual(g.onProbeResult(isDialog: true, pid: 10, now: 0), .startJob(jobID: 1))
        XCTAssertEqual(g.entries[10], .init(jobID: 1, extra: 0, registeredAt: 0))
    }
    func testNotDialogPassesAndRegistersNothing() {
        _ = press(pid: 10, at: 0)
        XCTAssertEqual(g.onProbeResult(isDialog: false, pid: 10, now: 0), .passThrough)
        XCTAssertTrue(g.entries.isEmpty)
    }
    func testPressWithinWindowCountsWithoutProbe() {
        start(pid: 10, at: 0)
        XCTAssertEqual(press(pid: 10, at: 1.0), .swallowAndCount)
        XCTAssertEqual(g.entries[10]?.extra, 1)
    }
    func testPressAfterWindowProbes() {
        start(pid: 10, at: 0)
        XCTAssertEqual(press(pid: 10, at: 1.6), .probe)
        XCTAssertEqual(g.onProbeResult(isDialog: false, pid: 10, now: 1.6), .passThrough)
        XCTAssertEqual(g.entries[10]?.extra, 0)
        XCTAssertEqual(press(pid: 10, at: 1.7), .probe)
        XCTAssertEqual(g.onProbeResult(isDialog: true, pid: 10, now: 1.7), .countOnExisting)
        XCTAssertEqual(g.entries[10]?.extra, 1)
    }
    func testOtherPidUnaffected() {
        start(pid: 10, at: 0)
        XCTAssertEqual(press(pid: 20, at: 0.5), .probe)
        XCTAssertEqual(g.onProbeResult(isDialog: true, pid: 20, now: 0.5), .startJob(jobID: 2))
    }
    func testSuccessWithExtraEnqueuesFollowUp() {
        start(pid: 10, at: 0); _ = press(pid: 10, at: 0.2); _ = press(pid: 10, at: 0.4)
        XCTAssertEqual(g.onJobFinished(pid: 10, jobID: 1, succeeded: true, now: 3), .init(jobID: 2, step: 2))
        XCTAssertEqual(g.entries[10], .init(jobID: 2, extra: 0, registeredAt: 3))
    }
    func testSuccessWithoutExtraClears() {
        start(pid: 10, at: 0)
        XCTAssertNil(g.onJobFinished(pid: 10, jobID: 1, succeeded: true, now: 1))
        XCTAssertNil(g.entries[10])
    }
    func testFailureDropsExtraAndClears() {
        start(pid: 10, at: 0); _ = press(pid: 10, at: 0.2)
        XCTAssertNil(g.onJobFinished(pid: 10, jobID: 1, succeeded: false, now: 1))
        XCTAssertNil(g.entries[10])
    }
    func testMismatchedJobIDIgnored() {
        start(pid: 10, at: 0)
        XCTAssertNil(g.onJobFinished(pid: 10, jobID: 99, succeeded: true, now: 1))
        XCTAssertEqual(g.entries[10]?.jobID, 1)
    }
    func testExpireRemovesStaleEntries() {
        start(pid: 10, at: 0)
        XCTAssertEqual(g.expire(now: 19), [])
        XCTAssertEqual(g.expire(now: 21), [10])
        XCTAssertTrue(g.entries.isEmpty)
    }
}
