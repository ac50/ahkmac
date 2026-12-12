import Foundation

public enum TapGuardTuning {
    public static let activityProbeSpacing = 1.0     // at most one probe per second from input activity
    public static let backstopInterval = 3.0         // periodic probe
    public static let hintBurst: [Double] = [0, 0.25, 0.5, 1, 2]   // probes after a permission-change hint
    public static let confirmAfter = 1.0             // second failed probe must be at least this long after the first
    public static let quietAfterWake = 15.0          // never conclude "revoked" this soon after wake
    public static let reenableBudget = 3             // at most this many re-enables...
    public static let reenableWindow = 60.0          // ...per this many seconds; the next tapDisabled then stops
}

/// Decides when to disable, re-enable or stop the keyboard event tap.
///
/// If Accessibility is revoked while ahkmac runs, macOS can leave the active tap in place without
/// sending tapDisabled, and then drops every masked key and click system-wide. The trust APIs can
/// keep answering "trusted"; the reliable signal is a probe (creating a throwaway tap fails).
/// Disabling is fast and reversible (first failed probe); stopping is slow and final (a second
/// failure at least `confirmAfter` later). No verdict is reached within `quietAfterWake` of a wake
/// or while the login session is inactive, and failures in those times don't count toward one.
/// Only a passing probe re-enables the tap. Pure state machine; the glue drives it on one queue.
public struct TapGuard {
    public enum StopReason: Equatable { case accessRevoked, keepsTimingOut }
    /// `firstFailure` is the first failed probe of this suspension that counts toward a verdict.
    public enum Phase: Equatable { case active, suspended(firstFailure: Double?), stopped(StopReason) }
    public enum Effect: Equatable { case enableTap, disableTap, probe(after: Double), stop(StopReason) }

    public private(set) var phase: Phase = .active
    private var lastActivityProbe: Double?
    private var lastWake: Double?
    private var sessionActive = true
    private var reenables: [Double] = []

    public init() {}

    /// Rate limit for probes requested by input activity (true at most once per activityProbeSpacing).
    public mutating func shouldProbeOnActivity(now: Double) -> Bool {
        if case .stopped = phase { return false }
        if let last = lastActivityProbe, now - last < TapGuardTuning.activityProbeSpacing { return false }
        lastActivityProbe = now
        return true
    }

    public mutating func onProbe(ok: Bool, now: Double) -> [Effect] {
        switch phase {
        case .stopped:
            return []
        case .active:
            if ok { return [] }
            phase = .suspended(firstFailure: verdictAllowed(now: now) ? now : nil)
            return [.disableTap, .probe(after: TapGuardTuning.confirmAfter)]
        case .suspended(let first):
            if ok {
                phase = .active
                reenables = recentReenables(now: now) + [now]
                return [.enableTap]
            }
            guard verdictAllowed(now: now) else {
                phase = .suspended(firstFailure: nil)
                return [.probe(after: TapGuardTuning.confirmAfter)]
            }
            if let first, now - first >= TapGuardTuning.confirmAfter {
                phase = .stopped(.accessRevoked)
                return [.stop(.accessRevoked)]
            }
            phase = .suspended(firstFailure: first ?? now)
            return [.probe(after: TapGuardTuning.confirmAfter)]
        }
    }

    public mutating func onTapDisabled(now: Double) -> [Effect] {
        if case .stopped = phase { return [] }
        reenables = recentReenables(now: now)
        if reenables.count >= TapGuardTuning.reenableBudget {
            phase = .stopped(.keepsTimingOut)
            return [.stop(.keepsTimingOut)]
        }
        if case .active = phase { phase = .suspended(firstFailure: nil) }
        return [.probe(after: 0)]
    }

    public mutating func onWake(now: Double) {
        lastWake = now
    }

    public mutating func onSession(active: Bool, now: Double) {
        sessionActive = active
    }

    public static func message(for reason: StopReason) -> String {
        switch reason {
        case .accessRevoked:
            return "ahkmac stopped: its Accessibility permission was removed or turned off. Keyboard and mouse are no longer intercepted. To use it again, add ahkmac back in System Settings > Privacy & Security > Accessibility and open ahkmac."
        case .keepsTimingOut:
            return "ahkmac stopped: macOS kept disabling its keyboard hook. Open ahkmac to restart it."
        }
    }

    /// A failed probe counts toward "revoked" only while the session is active and outside the post-wake quiet period.
    private func verdictAllowed(now: Double) -> Bool {
        guard sessionActive else { return false }
        guard let wake = lastWake else { return true }
        return now - wake >= TapGuardTuning.quietAfterWake
    }

    /// Re-enables within the last reenableWindow seconds.
    private func recentReenables(now: Double) -> [Double] {
        reenables.filter { now - $0 <= TapGuardTuning.reenableWindow }
    }
}
