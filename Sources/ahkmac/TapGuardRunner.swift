import AhkMacCore
import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import notify   // notify_register_dispatch: <notify.h> is its own module, not part of Darwin

/// Runs `TapGuard` (AhkMacCore) for the keyboard tap. It probes whether ahkmac may still intercept
/// input and applies the guard's effects. On a stop it releases both taps, tells the user and exits
/// with code 3.
///
/// If Accessibility is revoked while ahkmac runs, macOS can leave the active keyboard tap in place
/// and drop every key press system-wide (FB24619068), often without a tapDisabled event, while
/// `AXIsProcessTrusted` and `CGPreflightPostEventAccess` keep answering "trusted". Creating a
/// throwaway active tap fails once the grant is gone, so that probe is the signal.
///
/// Probes run on input activity (at most once per `activityProbeSpacing`), every `backstopInterval`,
/// in a burst after a permission-change hint, and when the guard asks for one. At most one probe
/// the guard asked for is pending at a time (`pendingTimer`; the earlier deadline wins).
///
/// Threads: the `TapGuard`, the pending probe and the timers belong to `queue`, and every effect is
/// applied there, so a busy main thread cannot delay them. `noteActivity()` and `tapDisabled()` are
/// called from the keyboard tap callback on the main thread; they compare a timestamp at most and
/// hop to the queue, and never probe. Nothing else in ahkmac re-enables the keyboard tap.
final class TapGuardRunner {
    private let keyboardTap: CFMachPort
    private let mouseTap: CFMachPort?
    /// Runs on the main thread each time the guard re-enables the keyboard tap.
    private let onReenable: () -> Void
    private let queue: DispatchQueue

    // Guard queue only (the timers are set up in `start()`, before any of them can fire).
    private var tapGuard = TapGuard()
    /// Fires the one pending guard-requested probe; scheduled at the distant future while none is.
    private let pendingTimer: DispatchSourceTimer
    /// Uptime deadline of the pending probe, or nil when none is pending.
    private var pendingDeadline: Double?
    private let backstop: DispatchSourceTimer
    /// The previous probe result, for `--debug` (logged only when it changes).
    private var lastProbeResult: Bool?

    /// Main thread only: when `noteActivity()` last asked the queue for a probe.
    private var lastActivityDispatch = -Double.infinity

    /// `onReenable` runs on the main thread whenever the guard re-enables the keyboard tap: keys
    /// typed while it was disabled were never seen, so key state kept across them is stale.
    init(keyboardTap: CFMachPort, mouseTap: CFMachPort?, onReenable: @escaping () -> Void) {
        self.keyboardTap = keyboardTap
        self.mouseTap = mouseTap
        self.onReenable = onReenable
        let queue = DispatchQueue(label: "ahkmac.tapguard")
        self.queue = queue
        pendingTimer = DispatchSource.makeTimerSource(queue: queue)
        backstop = DispatchSource.makeTimerSource(queue: queue)
    }

    /// Starts the backstop timer and the permission-change, sleep/wake and session observers.
    /// Main thread, once, before the run loop starts.
    func start() {
        pendingTimer.setEventHandler { [weak self] in self?.pendingProbeDue() }
        pendingTimer.schedule(deadline: .distantFuture)
        pendingTimer.resume()

        let interval = TapGuardTuning.backstopInterval
        backstop.setEventHandler { [weak self] in self?.probeAndApply(trigger: "backstop") }
        backstop.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(100))
        backstop.resume()

        // Undocumented Darwin notification, posted when a privacy grant changes. The registration
        // lasts for the life of the process, so the token is not kept.
        let tcc = "com.apple.tcc.access.changed"
        var token: Int32 = 0
        let status = notify_register_dispatch(tcc, &token, queue) { [weak self] _ in self?.hint(tcc) }
        if status != 0 {
            log("cannot watch \(tcc) (notify status \(status)); the periodic permission check still runs")
        }

        // Posted when an Accessibility switch is toggled (not when the entry is removed).
        let accessibility = Notification.Name("com.apple.accessibility.api")
        forward(accessibility, from: DistributedNotificationCenter.default()) { $0.hint(accessibility.rawValue) }

        let workspace = NSWorkspace.shared.notificationCenter
        // Uptime stops during sleep, so recording the sleep as a wake as well puts a probe that runs
        // on wake, before didWake reaches the queue, inside the post-wake quiet period already.
        forward(NSWorkspace.willSleepNotification, from: workspace) { $0.wake("going to sleep") }
        forward(NSWorkspace.didWakeNotification, from: workspace) { $0.wake("woke") }
        forward(NSWorkspace.sessionDidBecomeActiveNotification, from: workspace) { $0.session(active: true) }
        forward(NSWorkspace.sessionDidResignActiveNotification, from: workspace) { $0.session(active: false) }

        queue.async { [weak self] in self?.trace("started; " + Self.trustSummary()) }
    }

    /// Main thread, from the keyboard tap callback on every event. Only compares a timestamp; at
    /// most once per `activityProbeSpacing` it asks the queue for a probe.
    func noteActivity() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastActivityDispatch >= TapGuardTuning.activityProbeSpacing else { return }
        lastActivityDispatch = now
        queue.async { [weak self] in
            guard let self else { return }
            // The guard's own limit is the authoritative one; the check above only saves the hop.
            guard tapGuard.shouldProbeOnActivity(now: Self.uptime()) else { return }
            probeAndApply(trigger: "input activity")
        }
    }

    /// Main thread, from the keyboard tap callback: macOS disabled the tap after a callback timeout.
    func tapDisabled() {
        queue.async { [weak self] in
            guard let self else { return }
            trace("macOS disabled the keyboard tap (timeout)")
            drive("the tap timed out") { $0.onTapDisabled(now: Self.uptime()) }
        }
    }

    /// Creates a throwaway active keyboard tap; NULL means ahkmac may no longer intercept input.
    /// The tap is never added to a run loop. Guard queue only, never in the tap callback.
    static func probe() -> Bool {
        guard let p = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .defaultTap,
                                        eventsOfInterest: (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue),
                                        callback: { _, _, e, _ in Unmanaged.passUnretained(e) }, userInfo: nil)
        else { return false }
        CGEvent.tapEnable(tap: p, enable: false); CFMachPortInvalidate(p)   // never added to a run loop
        return true
    }

    // MARK: - Guard queue

    /// Probes now and feeds the result to the guard. Nothing runs once the guard has stopped.
    private func probeAndApply(trigger: String) {
        if case .stopped = tapGuard.phase { return }
        let ok = Self.probe()
        let now = Self.uptime()
        if ok != lastProbeResult {
            lastProbeResult = ok
            trace("probe \(ok ? "passed" : "FAILED") (\(trigger)); " + Self.trustSummary())
        }
        drive("a \(ok ? "passing" : "failed") probe (\(trigger))") { $0.onProbe(ok: ok, now: now) }
    }

    /// Feeds one input to the guard, logs a phase change and applies the effects in order.
    private func drive(_ cause: String, _ input: (inout TapGuard) -> [TapGuard.Effect]) {
        let before = tapGuard.phase
        let effects = input(&tapGuard)
        if tapGuard.phase != before {
            trace("phase \(Self.describe(tapGuard.phase)) after \(cause)")
        }
        for effect in effects { apply(effect) }
    }

    private func apply(_ effect: TapGuard.Effect) {
        trace("effect: " + Self.describe(effect))
        switch effect {
        case .disableTap:
            CGEvent.tapEnable(tap: keyboardTap, enable: false)
        case .enableTap:
            // Queued before the enable, so the main thread runs it ahead of the first event the
            // re-enabled tap delivers.
            let reset = onReenable
            DispatchQueue.main.async { reset() }
            CGEvent.tapEnable(tap: keyboardTap, enable: true)
        case .probe(let delay):
            schedulePendingProbe(after: delay)
        case .stop(let reason):
            stop(reason)
        }
    }

    /// Keeps at most one guard-requested probe pending: of two deadlines, the earlier one wins.
    /// Activity, backstop and hint probes run separately and never add a pending one themselves.
    private func schedulePendingProbe(after delay: Double) {
        let deadline = Self.uptime() + delay
        if let pending = pendingDeadline, pending <= deadline { return }
        pendingDeadline = deadline
        pendingTimer.schedule(deadline: .now() + delay)
        trace("pending probe at uptime \(Self.format(deadline))")
    }

    private func pendingProbeDue() {
        pendingDeadline = nil
        trace("pending probe due; none pending now")
        probeAndApply(trigger: "requested by the guard")
    }

    /// A permission-change hint: probes at each `hintBurst` delay.
    private func hint(_ name: String) {
        trace("hint \(name); probing after \(TapGuardTuning.hintBurst) s")
        for delay in TapGuardTuning.hintBurst {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.probeAndApply(trigger: "hint") }
        }
    }

    private func wake(_ event: String) {
        tapGuard.onWake(now: Self.uptime())
        trace("\(event): no verdict for \(TapGuardTuning.quietAfterWake) s; phase \(Self.describe(tapGuard.phase))")
    }

    private func session(active: Bool) {
        let now = Self.uptime()
        tapGuard.onSession(active: active, now: now)
        // Coming back from a fast user switch gets the same quiet period as a wake.
        if active { tapGuard.onWake(now: now) }
        trace("login session \(active ? "active" : "inactive"); phase \(Self.describe(tapGuard.phase))")
    }

    /// Final: releases both taps, tells the user and exits with code 3, falling back to `_exit`
    /// if the main thread does not get to it within 2 s.
    private func stop(_ reason: TapGuard.StopReason) {
        // Armed first, on a queue of its own, so it fires even if this queue or the main thread is stuck.
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { _exit(3) }
        backstop.cancel()
        pendingTimer.cancel()
        pendingDeadline = nil
        CGEvent.tapEnable(tap: keyboardTap, enable: false)
        CFMachPortInvalidate(keyboardTap)
        if let mouseTap {
            CGEvent.tapEnable(tap: mouseTap, enable: false)
            CFMachPortInvalidate(mouseTap)
        }
        let message = TapGuard.message(for: reason)
        log(message)
        if isatty(STDERR_FILENO) == 0 {
            // Launched as an app: stderr goes nowhere. A notice does not wait for an answer.
            _ = CFUserNotificationDisplayNotice(0, CFOptionFlags(kCFUserNotificationStopAlertLevel),
                                                nil, nil, nil,
                                                "ahkmac" as CFString, message as CFString, nil)
        }
        DispatchQueue.main.async { exit(3) }
    }

    // MARK: - Helpers

    /// Observes `name` in `center`. The notification arrives on the posting thread (the main
    /// thread here); `handler` runs on the guard queue.
    private func forward(_ name: Notification.Name, from center: NotificationCenter,
                         to handler: @escaping (TapGuardRunner) -> Void) {
        _ = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in
                if let self { handler(self) }
            }
        }
    }

    /// `--debug` only, with the uptime the guard works in.
    private func trace(_ message: @autoclosure () -> String) {
        guard Debug.enabled else { return }
        let text = message()
        Debug.log("tap guard \(Self.format(Self.uptime())): \(text)")
    }

    private static func uptime() -> Double { ProcessInfo.processInfo.systemUptime }

    private static func format(_ uptime: Double) -> String { String(format: "%.3f", uptime) }

    /// For `--debug` only: ahkmac never decides on these, which can keep answering "trusted".
    private static func trustSummary() -> String {
        "AXIsProcessTrusted \(AXIsProcessTrusted()), CGPreflightPostEventAccess \(CGPreflightPostEventAccess())"
    }

    private static func describe(_ effect: TapGuard.Effect) -> String {
        switch effect {
        case .disableTap: return "disable the keyboard tap"
        case .enableTap: return "re-enable the keyboard tap"
        case .probe(let delay): return "probe in \(delay) s"
        case .stop(let reason): return "stop (\(reason))"
        }
    }

    private static func describe(_ phase: TapGuard.Phase) -> String {
        switch phase {
        case .active: return "active"
        case .suspended(let first):
            return "suspended (first counted failure: " + (first.map { "uptime \(format($0))" } ?? "none") + ")"
        case .stopped(let reason): return "stopped (\(reason))"
        }
    }
}
