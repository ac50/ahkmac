import AhkMacCore
import ApplicationServices
import CoreGraphics
import Foundation

/// Marker set on every event ahkmac synthesizes so the tap callback can
/// pass them through untouched (prevents self-triggering loops).
let syntheticEventMarker: Int64 = 0x61686B6D // "ahkm"

func log(_ message: String) {
    fputs("ahkmac: \(message)\n", stderr)
}

final class Remapper {
    let configPath: String
    /// Decides when the keyboard tap is disabled, re-enabled or stopped. Set in main.swift before
    /// the run loop starts; the only thing that may re-enable the keyboard tap.
    var tapGuard: TapGuardRunner?
    private var resolver: KeymapResolver
    private var engine: HotstringEngine
    /// Physical key codes whose keyDown was rewritten; their keyUp gets the
    /// same rewrite even if the modifiers were already released.
    private var activeRewrites: [UInt16: Chord] = [:]
    private let eventSource = CGEventSource(stateID: .hidSystemState)
    private let frontmostApp: () -> (pid: pid_t, bundleID: String?)?
    private var macros: [MacroDef]
    private let macroRunner: MacroRunner
    private var macroHeldKeys: Set<UInt16> = []
    private let jumpMethod: JumpMethod
    /// finder-folder decisions and in-flight jumps (spec 5.1, 5.3). Main thread only; kept on reload.
    private var gate = FinderFolderGate()
    /// Shares the action queue with macros (spec 5.3). Kept on reload.
    private lazy var jumper: FinderJumper = FinderJumper(
        queue: macroRunner.queue, source: eventSource, method: jumpMethod,
        onFinished: { [weak self] pid, jobID, ok in self?.jobFinished(pid: pid, jobID: jobID, succeeded: ok) })

    init(config: Config, configPath: String,
         frontmostApp: @escaping () -> (pid: pid_t, bundleID: String?)?, jumpMethod: JumpMethod) {
        self.configPath = configPath
        self.resolver = KeymapResolver(rules: config.keymaps)
        self.engine = HotstringEngine(rules: config.hotstrings)
        self.frontmostApp = frontmostApp
        self.macros = config.macros
        self.macroRunner = MacroRunner(source: eventSource)
        self.jumpMethod = jumpMethod
    }

    func reload() {
        do {
            let config = try loadConfig(atPath: configPath)
            resolver = KeymapResolver(rules: config.keymaps)
            engine = HotstringEngine(rules: config.hotstrings)
            macros = config.macros
            activeRewrites.removeAll()
            log("reloaded \(configPath): \(config.keymaps.count) keymaps, \(config.hotstrings.count) hotstrings, \(config.macros.count) macros")
        } catch {
            log("reload failed, keeping current config: \(error)")
        }
    }

    /// Main thread, when the tap guard re-enables the keyboard tap. Keys typed while the tap was
    /// disabled were never seen, so the hotstring buffer could fire over text it never saw, and a
    /// remembered rewrite or swallowed macro key could catch an unrelated keyUp.
    func resetTransientState() {
        dispatchPrecondition(condition: .onQueue(.main))
        engine.reset()
        activeRewrites.removeAll()
        macroHeldKeys.removeAll()
    }

    /// The keyboard tap's callback (main thread). No permission probe runs here (see TapGuardRunner).
    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout:
            // Only the tap guard re-enables the tap, after a probe shows ahkmac may still intercept input.
            tapGuard?.tapDisabled()
            return Unmanaged.passUnretained(event)
        case .tapDisabledByUserInput:
            // An explicit disable, including the tap guard's own: never re-enable it here, and don't
            // count it toward the guard's timeout limit.
            return Unmanaged.passUnretained(event)
        default:
            break
        }
        tapGuard?.noteActivity()
        if event.getIntegerValueField(.eventSourceUserData) == syntheticEventMarker {
            return Unmanaged.passUnretained(event)
        }
        switch type {
        case .keyDown:
            let front = frontmostApp()
            noteIfFinder(front)
            return handleKeyDown(event, front: front)
        case .keyUp:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            if macroHeldKeys.remove(keyCode) != nil {
                activeRewrites.removeValue(forKey: keyCode)   // clear a stale chord rewrite for this keyCode
                return nil                                    // 宏绑定键的抬起也吞掉
            }
            if let target = activeRewrites.removeValue(forKey: keyCode) {
                rewrite(event, to: target)
            }
            return Unmanaged.passUnretained(event)
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    /// The listen-only mouse tap's callback (main thread). It sees mouse buttons but cannot change
    /// or block them, so clicks keep working whatever happens to the keyboard tap.
    func handleMouse(type: CGEventType) {
        switch type {
        case .leftMouseDown, .rightMouseDown:
            noteIfFinder(frontmostApp())
            engine.reset()
        case .leftMouseUp:
            // After a drag (moving a window, reordering tabs) or a tab click has finished.
            noteIfFinder(frontmostApp())
        default:
            break
        }
    }

    /// Spec 5.8, remembered Finder state: a key press, click or left mouse release while Finder is
    /// frontmost schedules a debounced snapshot. Only the debounce runs here, no window list or AX call.
    private func noteIfFinder(_ front: (pid: pid_t, bundleID: String?)?) {
        if front?.bundleID == FinderWindowsReader.finderBundleID { FinderSnapshot.shared.noteFinderActivity() }
    }

    private func handleKeyDown(_ event: CGEvent, front: (pid: pid_t, bundleID: String?)?) -> Unmanaged<CGEvent>? {
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let pressed = Modifiers(flags: event.flags)
        let app = front?.bundleID
        engine.setActiveApp(app)

        if let rule = resolver.resolve(keyCode: keyCode, pressed: pressed, app: app) {
            engine.reset()
            switch rule.target {
            case .chord:
                let target = rule.chordOutput(pressed: pressed)!
                activeRewrites[keyCode] = target
                rewrite(event, to: target)
                return Unmanaged.passUnretained(event)
            case .macro(let index):
                engine.reset()
                if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                    return nil                    // 长按自动重复:吞掉但不重放宏
                }
                macroHeldKeys.insert(keyCode)
                macroRunner.run(macros[index])
                return nil
            case .finderFolder:
                return handleFinderFolder(event, keyCode: keyCode, front: front)
            }
        }
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0, macroHeldKeys.contains(keyCode) {
            // A modifier was released mid-hold, so the resolver no longer matches;
            // swallow the autorepeat instead of leaking it through as typed text.
            return nil
        }
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
           let target = activeRewrites[keyCode] {
            // A modifier was released mid-hold; keep autorepeats consistent.
            rewrite(event, to: target)
            return Unmanaged.passUnretained(event)
        }
        activeRewrites.removeValue(forKey: keyCode)

        if pressed.contains(.cmd) || pressed.contains(.ctrl) {
            engine.reset()
            return Unmanaged.passUnretained(event)
        }
        if keyCode == UInt16(EventSynthesis.backspaceKeyCode) {
            if pressed.isEmpty || pressed == [.shift] {
                engine.handleBackspace()
            } else {
                engine.reset() // opt+delete removes a whole word; buffer can't track that
            }
            return Unmanaged.passUnretained(event)
        }
        guard let ch = typedCharacter(of: event) else {
            engine.reset()
            return Unmanaged.passUnretained(event)
        }
        guard let firing = engine.handleCharacter(ch) else {
            return Unmanaged.passUnretained(event)
        }
        post(firing, originalEvent: event)
        return nil // suppress the event that completed the trigger
    }

    // MARK: - finder-folder

    /// Spec 5.1, synchronously in the callback. A swallowed press is handled like a macro key:
    /// its keyCode joins `macroHeldKeys`, so its keyUp and autorepeats are swallowed as well.
    private func handleFinderFolder(_ event: CGEvent, keyCode: UInt16,
                                    front: (pid: pid_t, bundleID: String?)?) -> Unmanaged<CGEvent>? {
        let now = ProcessInfo.processInfo.systemUptime
        expireStaleJumps(now: now)
        let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let keyHeldSwallowed = macroHeldKeys.contains(keyCode)
        guard let front else {
            // Nothing to probe. An autorepeat of a swallowed press stays swallowed (spec 5.1 step 1).
            if !isAutorepeat { Debug.log("finder-folder press: no frontmost app, passed through") }
            return isAutorepeat && keyHeldSwallowed ? nil : Unmanaged.passUnretained(event)
        }
        let decision = gate.onKeyDown(isAutorepeat: isAutorepeat, keyHeldSwallowed: keyHeldSwallowed,
                                      frontIsFinder: front.bundleID == FinderWindowsReader.finderBundleID,
                                      pid: front.pid, now: now)
        if !isAutorepeat {
            Debug.log("finder-folder press: \(front.bundleID ?? "no bundle ID") (pid \(front.pid)), gate \(decision)")
        }
        switch decision {
        case .passThrough: return Unmanaged.passUnretained(event)
        case .swallow: return nil
        case .swallowAndCount: return swallowHeld(keyCode)
        case .probe: break
        }

        let outcome = DialogProbe.run(reader: AXElementReader(pid: front.pid),
                                      now: { ProcessInfo.processInfo.systemUptime },
                                      budget: FinderFolderTuning.probeBudget,
                                      osMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
                                      identifierOnlyFromMajor: FinderFolderTuning.identifierOnlyFromMajor)
        let probed = ProcessInfo.processInfo.systemUptime
        let action = gate.onProbeResult(isDialog: outcome.isDialog, pid: front.pid, now: probed)
        Debug.log(Self.probeSummary(outcome, milliseconds: Int((probed - now) * 1000), action: action))
        if let window = outcome.window {
            Debug.dump(pid: front.pid, root: window, label: "press", valuesUnder: nil)
        }
        switch action {
        case .passThrough:
            return Unmanaged.passUnretained(event)
        case .countOnExisting:
            return swallowHeld(keyCode)
        case .startJob(let jobID):
            jumper.enqueue(JumpJob(pid: front.pid, jobID: jobID, step: 1, isFollowUp: false,
                                   pressCandidate: outcome.candidate))
            return swallowHeld(keyCode)
        }
    }

    /// Swallows a press the way a macro key is swallowed (spec 5.1 step 6).
    private func swallowHeld(_ keyCode: UInt16) -> Unmanaged<CGEvent>? {
        engine.reset()
        macroHeldKeys.insert(keyCode)
        return nil
    }

    /// Spec 5.3 watchdog: clears entries that have not reported within `watchdog` seconds.
    private func expireStaleJumps(now: Double) {
        for pid in gate.expire(now: now) {
            log("finder-folder: the jump for pid \(pid) did not report within "
                + "\(Int(FinderFolderTuning.watchdog)) s; its entry was cleared")
        }
    }

    /// Spec 5.3: a jump's report. Only a successful jump with extra presses gets a follow-up;
    /// otherwise the entry and its extra presses are dropped. The watchdog runs first, so a
    /// report that comes after it would have fired is not honoured.
    private func jobFinished(pid: pid_t, jobID: Int, succeeded: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        let now = ProcessInfo.processInfo.systemUptime
        expireStaleJumps(now: now)
        let extra = gate.entries[pid].flatMap { $0.jobID == jobID ? $0.extra : nil }
        guard let followUp = gate.onJobFinished(pid: pid, jobID: jobID, succeeded: succeeded,
                                                now: now) else {
            Debug.log("finder-folder: jump \(jobID) \(succeeded ? "succeeded" : "failed"); "
                + (extra.map { "entry cleared, \($0) extra press(es) dropped" }
                   ?? "no matching entry (cleared by the watchdog?), ignored"))
            return
        }
        Debug.log("finder-folder: jump \(jobID) succeeded; follow-up jump \(followUp.jobID), step \(followUp.step)")
        jumper.enqueue(JumpJob(pid: pid, jobID: followUp.jobID, step: followUp.step, isFollowUp: true,
                               pressCandidate: nil))
    }

    /// The `--debug` line of one probe at a press (spec 7.1).
    private static func probeSummary(_ outcome: ProbeOutcome<AXUIElement>, milliseconds: Int,
                                     action: FinderFolderGate.ProbeAction) -> String {
        let result: String
        switch outcome.reason {
        case .dialog(let match): result = "dialog, matchedBy \(match.rawValue)"
        case .notDialog: result = "not a dialog"
        case .timedOut: result = "AX timeout"
        case .budgetExceeded: result = "probe budget exceeded"
        case .failed(let code): result = "AX error \(code)"
        }
        let window = outcome.windowInfo.map(Debug.summary) ?? "none"
        let candidate = outcome.candidateInfo.map(Debug.summary) ?? "none"
        return "finder-folder probe: \(result), \(outcome.calls) AX call(s), \(milliseconds) ms; "
            + "W [\(window)], candidate [\(candidate)], goToAlreadyOpen \(outcome.goToAlreadyOpen); \(action)"
    }

    private func typedCharacter(of event: CGEvent) -> Character? {
        var length = 0
        var units = [UniChar](repeating: 0, count: 8)
        event.keyboardGetUnicodeString(maxStringLength: units.count,
                                       actualStringLength: &length,
                                       unicodeString: &units)
        let text = String(utf16CodeUnits: units, count: length)
        guard text.count == 1 else { return nil }
        return text.first
    }

    private func rewrite(_ event: CGEvent, to target: Chord) {
        event.setIntegerValueField(.keyboardEventKeycode, value: Int64(target.keyCode))
        event.flags = target.modifiers.cgFlags
    }

    private func post(_ firing: Firing, originalEvent: CGEvent) {
        EventSynthesis.postBackspaces(firing.backspaces, source: eventSource)
        switch firing.output {
        case .text(let text, let repost):
            EventSynthesis.postText(text, source: eventSource)
            if repost { EventSynthesis.post(originalEvent.copy()) }  // 结束符重放,保留原 flags
        case .macro(let index):
            macroRunner.run(macros[index])                           // 结束符已吞掉,不重放
        }
    }
}

extension Modifiers {
    init(flags: CGEventFlags) {
        self = []
        if flags.contains(.maskCommand) { insert(.cmd) }
        if flags.contains(.maskAlternate) { insert(.opt) }
        if flags.contains(.maskControl) { insert(.ctrl) }
        if flags.contains(.maskShift) { insert(.shift) }
        if flags.contains(.maskSecondaryFn) { insert(.fn) }
    }

    var cgFlags: CGEventFlags {
        var flags: CGEventFlags = []
        if contains(.cmd) { flags.insert(.maskCommand) }
        if contains(.opt) { flags.insert(.maskAlternate) }
        if contains(.ctrl) { flags.insert(.maskControl) }
        if contains(.shift) { flags.insert(.maskShift) }
        if contains(.fn) { flags.insert(.maskSecondaryFn) }
        return flags
    }
}
