import XCTest
@testable import AhkMacCore

final class TapGuardTests: XCTestCase {
    typealias T = TapGuardTuning
    var g = TapGuard()

    override func setUp() { g = TapGuard() }

    func ok(at now: Double) -> [TapGuard.Effect] { g.onProbe(ok: true, now: now) }
    func fail(at now: Double) -> [TapGuard.Effect] { g.onProbe(ok: false, now: now) }
    /// macOS disables the tap, then the probe passes: one re-enable.
    func timeoutCycle(at now: Double) {
        XCTAssertEqual(g.onTapDisabled(now: now), [.probe(after: 0)])
        XCTAssertEqual(ok(at: now), [.enableTap])
    }

    func testProbeOkWhileActiveDoesNothing() {
        XCTAssertEqual(ok(at: 0), [])
        XCTAssertEqual(g.phase, .active)
    }
    func testFirstFailureDisablesAndSchedulesConfirmation() {
        XCTAssertEqual(fail(at: 5), [.disableTap, .probe(after: 1.0)])
        XCTAssertEqual(g.phase, .suspended(firstFailure: 5))
    }
    func testSecondFailureStopsOnlyAfterConfirmAfter() {
        _ = fail(at: 5)
        XCTAssertEqual(fail(at: 5.5), [.probe(after: 1.0)])
        XCTAssertEqual(g.phase, .suspended(firstFailure: 5))
        XCTAssertEqual(fail(at: 6), [.stop(.accessRevoked)])
        XCTAssertEqual(g.phase, .stopped(.accessRevoked))
    }
    func testPassingProbeReenablesAndStartsOver() {
        _ = fail(at: 5)
        XCTAssertEqual(ok(at: 6), [.enableTap])
        XCTAssertEqual(g.phase, .active)
        XCTAssertEqual(fail(at: 7), [.disableTap, .probe(after: 1.0)])
        XCTAssertEqual(g.phase, .suspended(firstFailure: 7))
    }

    func testNoVerdictSoonAfterWake() {
        g.onWake(now: 100)
        XCTAssertEqual(fail(at: 101), [.disableTap, .probe(after: 1.0)])
        XCTAssertEqual(fail(at: 103), [.probe(after: 1.0)])
        XCTAssertEqual(fail(at: 114.9), [.probe(after: 1.0)])
        XCTAssertEqual(g.phase, .suspended(firstFailure: nil))
        // Failures in the quiet period don't count: two more after it are needed.
        XCTAssertEqual(fail(at: 116), [.probe(after: 1.0)])
        XCTAssertEqual(g.phase, .suspended(firstFailure: 116))
        XCTAssertEqual(fail(at: 118), [.stop(.accessRevoked)])
    }
    func testSameFailuresAfterQuietPeriodStop() {
        g.onWake(now: 100)
        XCTAssertEqual(fail(at: 116), [.disableTap, .probe(after: 1.0)])
        XCTAssertEqual(fail(at: 118), [.stop(.accessRevoked)])
    }
    func testWakeDuringSuspensionRestartsConfirmation() {
        _ = fail(at: 50)
        g.onWake(now: 60)
        XCTAssertEqual(fail(at: 61), [.probe(after: 1.0)])
        XCTAssertEqual(g.phase, .suspended(firstFailure: nil))
    }

    func testNoVerdictWhileSessionInactive() {
        g.onSession(active: false, now: 0)
        XCTAssertEqual(fail(at: 1), [.disableTap, .probe(after: 1.0)])
        for t in stride(from: 2.0, through: 30, by: 1) {
            XCTAssertEqual(fail(at: t), [.probe(after: 1.0)])
        }
        XCTAssertEqual(g.phase, .suspended(firstFailure: nil))
        // Back in the session: the quiet period runs first, then two failures are needed.
        g.onSession(active: true, now: 30.5)
        XCTAssertEqual(fail(at: 31), [.probe(after: 1.0)])
        XCTAssertEqual(g.phase, .suspended(firstFailure: nil))
        let quietEnd = 30.5 + T.quietAfterWake
        XCTAssertEqual(fail(at: quietEnd), [.probe(after: 1.0)])
        XCTAssertEqual(g.phase, .suspended(firstFailure: quietEnd))
        XCTAssertEqual(fail(at: quietEnd + 1), [.stop(.accessRevoked)])
    }
    func testFailureWhileSwitchedOutRestartsConfirmation() {
        _ = fail(at: 1)
        g.onSession(active: false, now: 1.5)
        XCTAssertEqual(fail(at: 2.5), [.probe(after: 1.0)])
        g.onSession(active: true, now: 3)
        // The failure at 1 no longer counts: the first one after the quiet period starts over.
        XCTAssertEqual(fail(at: 3 + T.quietAfterWake), [.probe(after: 1.0)])
        XCTAssertEqual(g.phase, .suspended(firstFailure: 3 + T.quietAfterWake))
    }
    func testSessionReactivationStartsQuietPeriod() {
        g.onSession(active: false, now: 10)
        g.onSession(active: true, now: 20)
        let quietEnd = 20 + T.quietAfterWake
        XCTAssertEqual(fail(at: 20), [.disableTap, .probe(after: 1.0)])
        for t in stride(from: 20.5, to: quietEnd, by: 0.5) {
            XCTAssertEqual(fail(at: t), [.probe(after: 1.0)], "at \(t)")
        }
        XCTAssertEqual(g.phase, .suspended(firstFailure: nil))
        XCTAssertEqual(fail(at: quietEnd), [.probe(after: 1.0)])
        XCTAssertEqual(fail(at: quietEnd + 1), [.stop(.accessRevoked)])
    }
    func testSleepStartsQuietPeriod() {
        g.onSleep(now: 100)
        XCTAssertEqual(fail(at: 100), [.disableTap, .probe(after: 1.0)])
        XCTAssertEqual(fail(at: 114.9), [.probe(after: 1.0)])
        XCTAssertEqual(g.phase, .suspended(firstFailure: nil))
        XCTAssertEqual(fail(at: 115), [.probe(after: 1.0)])
        XCTAssertEqual(g.phase, .suspended(firstFailure: 115))
    }

    func testFourthTimeoutWithinWindowStops() {
        timeoutCycle(at: 0); timeoutCycle(at: 20); timeoutCycle(at: 40)
        XCTAssertEqual(g.onTapDisabled(now: 50), [.stop(.keepsTimingOut)])
        XCTAssertEqual(g.phase, .stopped(.keepsTimingOut))
    }
    func testReenablesOlderThanWindowDontCount() {
        timeoutCycle(at: 0); timeoutCycle(at: 20); timeoutCycle(at: 40)
        XCTAssertEqual(g.onTapDisabled(now: 61), [.probe(after: 0)])
        XCTAssertEqual(g.phase, .suspended(firstFailure: nil))
        XCTAssertEqual(ok(at: 61), [.enableTap])
        XCTAssertEqual(g.onTapDisabled(now: 79), [.stop(.keepsTimingOut)])
    }
    func testRecoveriesFromFailedProbesCountTowardBudget() {
        for t in [0.0, 2, 4] {
            _ = fail(at: t)
            XCTAssertEqual(ok(at: t + 1), [.enableTap])
        }
        XCTAssertEqual(g.onTapDisabled(now: 6), [.stop(.keepsTimingOut)])
    }
    func testTimeoutWhileActiveProbesAtOnce() {
        XCTAssertEqual(g.onTapDisabled(now: 3), [.probe(after: 0)])
        XCTAssertEqual(g.phase, .suspended(firstFailure: nil))
        // macOS already disabled the tap: a failed probe only schedules the confirmation.
        XCTAssertEqual(fail(at: 3), [.probe(after: 1.0)])
        XCTAssertEqual(g.phase, .suspended(firstFailure: 3))
        XCTAssertEqual(fail(at: 4), [.stop(.accessRevoked)])
    }
    func testTimeoutWhileSuspendedKeepsFirstFailure() {
        _ = fail(at: 0)
        XCTAssertEqual(g.onTapDisabled(now: 0.5), [.probe(after: 0)])
        XCTAssertEqual(g.phase, .suspended(firstFailure: 0))
        XCTAssertEqual(fail(at: 1), [.stop(.accessRevoked)])
    }
    func testTimeoutWhileSuspendedStopsWhenBudgetSpent() {
        timeoutCycle(at: 0); timeoutCycle(at: 1); timeoutCycle(at: 2)
        _ = fail(at: 3)
        XCTAssertEqual(g.onTapDisabled(now: 3.5), [.stop(.keepsTimingOut)])
        XCTAssertEqual(g.phase, .stopped(.keepsTimingOut))
    }

    func testStoppedIsFinal() {
        var revoked = TapGuard()
        _ = revoked.onProbe(ok: false, now: 0); _ = revoked.onProbe(ok: false, now: 1)
        g = TapGuard()
        timeoutCycle(at: 0); timeoutCycle(at: 1); timeoutCycle(at: 2)
        _ = g.onTapDisabled(now: 3)
        let stoppedGuards: [(TapGuard.StopReason, TapGuard)] = [(.accessRevoked, revoked), (.keepsTimingOut, g)]
        for (reason, stopped) in stoppedGuards {
            var s = stopped
            XCTAssertEqual(s.phase, .stopped(reason))
            XCTAssertEqual(s.onProbe(ok: true, now: 10), [])
            XCTAssertEqual(s.onProbe(ok: false, now: 11), [])
            XCTAssertEqual(s.onTapDisabled(now: 12), [])
            s.onWake(now: 13)
            s.onSession(active: false, now: 14)
            s.onSession(active: true, now: 15)
            XCTAssertEqual(s.onProbe(ok: true, now: 40), [])
            XCTAssertEqual(s.onProbe(ok: false, now: 41), [])
            XCTAssertFalse(s.shouldProbeOnActivity(now: 100))
            XCTAssertEqual(s.phase, .stopped(reason))
        }
    }

    func testActivityProbesAtMostOncePerSecond() {
        XCTAssertTrue(g.shouldProbeOnActivity(now: 0))
        XCTAssertFalse(g.shouldProbeOnActivity(now: 0.5))
        XCTAssertTrue(g.shouldProbeOnActivity(now: 1.0))
        XCTAssertFalse(g.shouldProbeOnActivity(now: 1.9))
        XCTAssertTrue(g.shouldProbeOnActivity(now: 2.0))
    }

    /// Fixed-seed LCG, so the property run is the same on every machine.
    struct LCG {
        var state: UInt64
        mutating func next(_ bound: UInt64) -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (state >> 33) % bound
        }
    }

    /// Over a pseudo-random input sequence: `.enableTap` comes only from a passing probe while
    /// suspended; `.stop(.accessRevoked)` needs two failures at least confirmAfter apart, both
    /// while the session is active and outside the post-wake quiet period, with no passing probe
    /// between; `.stop(.keepsTimingOut)` needs reenableBudget re-enables within reenableWindow.
    /// After each stop the run checks it is final, then starts over with a fresh guard.
    func testPropertiesOverPseudoRandomInputs() {
        var rng = LCG(state: 2026)
        var now = 0.0
        var session = true
        var lastWake: Double?
        var verdictFailures: [Double] = []  // failed probes since the last pass that could count
        var enables: [Double] = []
        var enableCount = 0, revokedCount = 0, timedOutCount = 0
        for step in 0..<1000 {
            var wasSuspended = false
            if case .suspended = g.phase { wasSuspended = true }
            var passingProbe = false
            var effects: [TapGuard.Effect] = []
            switch rng.next(100) {
            case 0..<30:
                passingProbe = true
                effects = g.onProbe(ok: true, now: now)
                verdictFailures = []
            case 30..<55:
                effects = g.onProbe(ok: false, now: now)
                let allowed = session && (lastWake.map { now - $0 >= T.quietAfterWake } ?? true)
                if effects.contains(.stop(.accessRevoked)) {
                    XCTAssertTrue(allowed, "step \(step)")
                    XCTAssertTrue(verdictFailures.contains { now - $0 >= T.confirmAfter }, "step \(step)")
                }
                if allowed { verdictFailures.append(now) }
            case 55..<65:
                effects = g.onTapDisabled(now: now)
                if effects.contains(.stop(.keepsTimingOut)) {
                    let recent = enables.filter { now - $0 <= T.reenableWindow }.count
                    XCTAssertGreaterThanOrEqual(recent, T.reenableBudget, "step \(step)")
                }
            case 65..<69:
                g.onWake(now: now)
                lastWake = now
            case 69..<74:
                session = rng.next(3) != 0
                g.onSession(active: session, now: now)
            default:
                now += rng.next(10) == 0 ? Double(20 + rng.next(50)) : Double(rng.next(30)) * 0.05
            }
            if effects.contains(.enableTap) {
                XCTAssertTrue(passingProbe && wasSuspended, "step \(step)")
                enableCount += 1
                enables.append(now)
            }
            guard case .stopped(let reason) = g.phase else {
                XCTAssertFalse(effects.contains(.stop(.accessRevoked)) || effects.contains(.stop(.keepsTimingOut)),
                               "step \(step)")
                continue
            }
            XCTAssertEqual(effects, [.stop(reason)], "step \(step)")
            if reason == .accessRevoked { revokedCount += 1 } else { timedOutCount += 1 }
            XCTAssertEqual(g.onProbe(ok: true, now: now), [], "step \(step)")
            XCTAssertEqual(g.onTapDisabled(now: now), [], "step \(step)")
            g = TapGuard()
            session = true
            lastWake = nil
            verdictFailures = []
            enables = []
        }
        // The run must actually reach every outcome it checks.
        XCTAssertGreaterThan(enableCount, 0)
        XCTAssertGreaterThan(revokedCount, 0)
        XCTAssertGreaterThan(timedOutCount, 0)
    }

    func testMessages() {
        XCTAssertEqual(TapGuard.message(for: .accessRevoked),
                       "ahkmac stopped: its Accessibility permission was removed or turned off. Keyboard and mouse are no longer intercepted. To use it again, add ahkmac back in System Settings > Privacy & Security > Accessibility and open ahkmac.")
        XCTAssertEqual(TapGuard.message(for: .keepsTimingOut),
                       "ahkmac stopped: macOS kept disabling its keyboard hook. Open ahkmac to restart it.")
    }
}
