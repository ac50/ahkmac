import AhkMacCore
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// One finder-folder jump (spec 5.3). `step` is 1 for a press and the number of extra presses
/// for a follow-up job. `pressCandidate` is the dialog seen at the press; only `--debug` uses it.
struct JumpJob {
    let pid: pid_t
    let jobID: Int
    let step: Int
    let isFollowUp: Bool
    let pressCandidate: AXUIElement?
}

/// Spec 5.4 and 5.5. Runs jumps one at a time on the action queue it shares with macros, so
/// synthesized keys never interleave with a macro's. Every AX call, every clipboard access and
/// the cycling state stay on that queue. Each job reports to `onFinished` on the main thread
/// exactly once, and reports success only when the Go To Folder sheet closed after Return.
///
/// Before every keystroke or write the target is checked again, and anything that cannot be
/// read counts as not satisfied (spec 5.0). Esc is never sent. Return is sent a second time
/// only after a full re-check.
final class FinderJumper {
    private let queue: DispatchQueue
    private let source: CGEventSource?
    private let method: JumpMethod
    private let onFinished: (_ pid: pid_t, _ jobID: Int, _ succeeded: Bool) -> Void
    /// Spec 5.4 step 4: the dialog of the last jump, the index used and when. Only on `queue`.
    private var cycle: (identity: DialogIdentity, element: AXUIElement, index: Int, at: TimeInterval)?

    init(queue: DispatchQueue, source: CGEventSource?, method: JumpMethod,
         onFinished: @escaping (_ pid: pid_t, _ jobID: Int, _ succeeded: Bool) -> Void) {
        self.queue = queue
        self.source = source
        self.method = method
        self.onFinished = onFinished
    }

    func enqueue(_ job: JumpJob) {
        queue.async { self.run(job) }
    }

    // MARK: - Job

    private func run(_ job: JumpJob) {
        dispatchPrecondition(condition: .onQueue(queue))
        let trace = Trace(jobID: job.jobID)
        var succeeded = false
        defer {
            let result = succeeded
            let report = onFinished
            DispatchQueue.main.async { report(job.pid, job.jobID, result) }
        }
        trace.note("start: pid \(job.pid), step \(job.step), \(job.isFollowUp ? "follow-up" : "press"), "
            + "method \(method.rawValue)")
        do {
            try perform(job, trace)
            succeeded = true
            trace.note("succeeded")
        } catch {
            let halt = error as? Halt ?? Halt.loud("\(error)")
            trace.note("ended: \(halt.reason)")
            switch halt.report {
            case .beepAndLog:
                Feedback.beep()
                log("finder-folder: \(halt.reason)")
            case .log:
                log("finder-folder: \(halt.reason)")
            case .silent:
                break
            }
        }
    }

    /// Spec 5.4 in order. A follow-up job checks the dialog (step 3) before asking Finder.
    private func perform(_ job: JumpJob, _ trace: Trace) throws {
        let reader = AXElementReader(pid: job.pid)
        let dialog: Dialog
        let paths: [String]
        if job.isFollowUp {
            dialog = try recheckDialog(job, reader, trace)
            paths = try finderFolders(trace)
            guard dialog.isFrontmost() else { throw Halt.quiet("frontmost app changed while asking Finder") }
        } else {
            paths = try finderFolders(trace)
            dialog = try recheckDialog(job, reader, trace)
        }
        let path = selectTarget(paths, job, dialog, trace)
        let match = try openGoTo(dialog, trace)
        try sendPath(path, dialog, match, trace)
        waitForSuggestions(path, dialog, match, trace)
        try pressReturn(path, dialog, match, trace)
    }

    // MARK: - Steps 1–4

    /// Spec 5.4 steps 1–2: the automation pre-check, then Finder's folders in jump order (5.8).
    private func finderFolders(_ trace: Trace) throws -> [String] {
        switch FinderQuery.permission() {
        case .granted, .finderNotRunning:
            break
        case .denied:
            Feedback.noticeOnce(.automationDenied)
            throw Halt.loud("not allowed to control Finder (-1743)")
        case .consentNeeded:
            FinderQuery.requestConsentIfIdle(onAnswer: Self.consentAnswered)
            Feedback.noticeOnce(.automationConsentPending)
            throw Halt.loud("waiting for the answer to the 'control Finder' prompt (-1744); press again after it")
        case .timedOut, .other:
            trace.note("finder permission unknown, asking Finder anyway")
        }
        switch FinderQuery.fetchRows() {
        case .rows(let rows):
            let paths = orderFolders(rows, trace)
            guard !paths.isEmpty else { throw Halt.loud("no Finder window shows a folder") }
            trace.note("finder folders: \(paths.count)")
            return paths
        case .denied:
            Feedback.noticeOnce(.automationDenied)
            throw Halt.loud("osascript: not allowed to control Finder (-1743)")
        case .launchFailed(let message):
            throw Halt.loud("cannot run osascript: \(message)")
        case .exited(let status, let stderr):
            throw Halt.loud("osascript exited \(status): \(stderr)")
        case .badOutput(let message):
            throw Halt.loud("cannot read Finder's folders: \(message)")
        case .timedOut:
            Feedback.noticeOnce(.automationMaybeWaiting)
            throw Halt.loud("osascript timed out (maybe waiting for the 'control Finder' prompt)")
        }
    }

    /// Spec 5.8: the shown tab of each Finder window (front to back), then each window's background
    /// tabs, then the rest. The windows are the on-screen ones. With none on screen (Finder on
    /// another Space) they are the ones remembered while the user was in Finder (`FinderSnapshot`),
    /// with the tab bars remembered alongside; when nothing usable is remembered, the all-windows
    /// list. Without Finder's pid or any Finder window the tab bars are not read; `FinderOrder.order`
    /// then falls back to AppleScript order.
    private func orderFolders(_ rows: [FinderRow], _ trace: Trace) -> [String] {
        let rowIDs = Set(rows.compactMap { $0.id })
        var onScreen: [ScreenWindow] = []
        var all: [ScreenWindow] = []
        var remembered: RememberedFinder?
        var windows: [ScreenWindow] = []
        var windowSource = FinderOrder.WindowSource.none
        var windowsLabel = "none"
        var bars: [TabBar] = []
        var barsNote = "tab bars: not read, Finder is not running"
        if let pid = FinderWindowsReader.finderPID() {
            onScreen = FinderWindowsReader.onScreenWindows(pid: pid)
            // `windowsForOrdering` looks at the all-windows list only without an on-screen window.
            if onScreen.isEmpty || Debug.enabled { all = FinderWindowsReader.allWindows(pid: pid) }
            remembered = FinderSnapshot.shared.latest()
            (windows, windowSource) = FinderOrder.windowsForOrdering(onScreen: onScreen,
                                                                     remembered: remembered?.windows ?? [],
                                                                     all: all, rowIDs: rowIDs)
            switch windowSource {
            case .onScreen, .all:
                windowsLabel = windowSource == .onScreen
                    ? "on-screen" : "all windows: Finder not on this Space, nothing usable remembered"
                let read = FinderWindowsReader.tabBars(pid: pid)
                bars = read.bars
                barsNote = read.note
            case .remembered:
                windowsLabel = "remembered: Finder not on this Space"
                // The other Space's tab bars cannot be read live; use the ones read with the windows.
                bars = remembered?.bars ?? []
                barsNote = "tab bars: \(bars.count) remembered, live AX read skipped"
            case .none:
                barsNote = "tab bars: not read, no Finder window in the window list"
            }
        }
        let result = FinderOrder.order(rows: rows, windows: windows, tabBars: bars)
        if Debug.enabled {
            traceOrder(trace, rows: rows, rowIDs: rowIDs, onScreen: onScreen, all: all,
                       remembered: windowSource == .onScreen ? nil : remembered, windowsLabel: windowsLabel,
                       bars: bars, barsNote: barsNote, result: result)
        }
        return result.paths
    }

    /// `--debug`, spec 5.8 rule 5: the three sources as read, the rule used per window, the final
    /// order. `remembered` is the snapshot when it was considered (no on-screen window).
    private func traceOrder(_ trace: Trace, rows: [FinderRow], rowIDs: Set<Int>, onScreen: [ScreenWindow],
                            all: [ScreenWindow], remembered: RememberedFinder?, windowsLabel: String,
                            bars: [TabBar], barsNote: String, result: FinderOrderResult) {
        for row in rows {
            let id = row.id.map { String($0) } ?? "none"
            let path = row.path ?? "none"
            trace.note("finder row #\(row.index): id \(id), bounds \(rectText(row.bounds)), "
                + "name \"\(row.name)\", path \(path)")
        }
        for window in onScreen {
            trace.note("on-screen window \(window.number): \(rectText(window.frame))")
        }
        for window in all {
            trace.note("all-windows window \(window.number): \(rectText(window.frame))")
        }
        if let snapshot = remembered {
            trace.note("remembered snapshot: \(String(format: "%.1f", snapshot.age)) s old, "
                + "\(snapshot.windows.count) window(s), \(snapshot.bars.count) tab bar(s)")
            for window in snapshot.windows {
                let state = rowIDs.contains(window.number) ? "open" : "closed (no row has this id)"
                trace.note("remembered window \(window.number): \(rectText(window.frame)), \(state)")
            }
        }
        trace.note("windows for ordering: \(windowsLabel)")
        for bar in bars {
            let title = bar.title.map { "\"\($0)\"" } ?? "none"
            let selected = bar.selected.map { String($0) } ?? "none"
            trace.note("tab bar \(rectText(bar.frame)), title \(title), tabs \(bar.tabs), selected \(selected)")
        }
        trace.note(barsNote)
        for line in result.notes { trace.note("finder order: \(line)") }
        for (index, path) in result.paths.enumerated() { trace.note("finder folder \(index + 1): \(path)") }
    }

    /// The answer to the consent prompt (any queue). A denial would otherwise go unseen: some
    /// systems keep reporting "consent needed" after a denial, so every press would only say
    /// "waiting for the prompt" (spec 5.7).
    private static func consentAnswered(_ answer: FinderPermission) {
        switch answer {
        case .denied:
            Feedback.noticeOnce(.automationDenied)
            log("finder-folder: not allowed to control Finder (-1743, answer to the consent request)")
        case .granted:
            log("finder-folder: Finder automation granted; press the hotkey again")
        default:
            break
        }
    }

    /// Spec 5.4 step 3: the job's app is still frontmost and a fresh probe still finds a dialog.
    /// While the app stays frontmost, a miss is retried every `recheckInterval` up to
    /// `recheckMax`: a sandboxed app's panel can be unreadable just after Go To Folder closes.
    private func recheckDialog(_ job: JumpJob, _ reader: AXElementReader, _ trace: Trace) throws -> Dialog {
        var probes = 0
        var lastReason: ProbeReason?
        let found = poll(every: FinderFolderTuning.recheckInterval, for: FinderFolderTuning.recheckMax) {
            () -> Result<Dialog, Halt>? in
            guard frontmostPid() == job.pid else { return .failure(Halt.quiet("frontmost app changed (step 3)")) }
            probes += 1
            let outcome = probeDialog(reader)
            lastReason = outcome.reason
            guard outcome.isDialog, let window = outcome.window, let panel = outcome.candidate else { return nil }
            return .success(Dialog(reader: reader, window: window, panel: panel,
                                   panelInfo: outcome.candidateInfo,
                                   allowFallback: outcome.reason == .dialog(.identifier),
                                   goToAlreadyOpen: outcome.goToAlreadyOpen))
        }
        func reason() -> String { lastReason.map { "\($0)" } ?? "none" }
        guard let found else { throw Halt.quiet("no dialog on re-check after \(probes) probe(s), last: \(reason())") }
        let dialog = try found.get()
        trace.note("re-check: \(reason()) after \(probes) probe(s), goToAlreadyOpen \(dialog.goToAlreadyOpen), "
            + "panel hash \(CFHash(dialog.panel)), same element as at press: "
            + (job.pressCandidate.map { "\(CFEqual(dialog.panel, $0))" } ?? "n/a"))
        return dialog
    }

    /// Spec 5.4 step 4. The state is updated as soon as a jump is tried, whatever its outcome,
    /// so a folder that cannot be reached does not block the cycle.
    private func selectTarget(_ paths: [String], _ job: JumpJob, _ dialog: Dialog, _ trace: Trace) -> String {
        let now = Clock.now()
        let identity = DialogIdentity(pid: job.pid, identifier: dialog.panelInfo?.identifier,
                                      role: dialog.panelInfo?.role, frame: dialog.panelInfo?.frame)
        var sameDialog = false
        if let last = cycle {
            let seconds = now - last.at
            let cfEqual = CFEqual(dialog.panel, last.element)
            // The attribute rule, before the gone check: without CFEqual, only when it holds can the
            // previous element's state change the answer, so only then (or for `--debug`) is it read.
            let byAttributes = DialogIdentity.isSameDialog(cfEqual: false, previous: last.identity, current: identity,
                                                           secondsSinceLastJump: seconds, previousGone: false)
            // A previous panel whose element reads as gone has closed: this dialog was reopened.
            // Only `.gone` counts; a timeout or other error is not proof that it closed.
            let goneMatters = !cfEqual && byAttributes
            let previousFetch = goneMatters || Debug.enabled ? dialog.reader.info(last.element) : nil
            let previousGone: Bool
            if case .failed(.gone)? = previousFetch { previousGone = true } else { previousGone = false }
            sameDialog = DialogIdentity.isSameDialog(cfEqual: cfEqual, previous: last.identity, current: identity,
                                                     secondsSinceLastJump: seconds, previousGone: previousGone)
            // Calibration (spec 5.0, §8.3-4), log only: which rule matched without CFEqual.
            trace.note("identity: CFEqual \(cfEqual), attributes match \(byAttributes && !previousGone), "
                + "\(Int(seconds)) s since the last jump, previous element "
                + (previousFetch.map(previousElementState) ?? "not read"))
        }
        let index = FinderFolder.nextCycleIndex(previous: cycle?.index, samePanel: sameDialog,
                                                step: job.step, count: paths.count)
        cycle = (identity: identity, element: dialog.panel, index: index, at: now)
        // Every path ends in "/" (`FinderOrder.order` keeps only those).
        let path = paths[index]
        trace.note("target \(index + 1) of \(paths.count) (same dialog: \(sameDialog), step \(job.step)): \(path)")
        return path
    }

    // MARK: - Step 5

    /// Spec 5.4 step 5: opens Go To Folder, or reuses an open one, and focuses its path field.
    private func openGoTo(_ dialog: Dialog, _ trace: Trace) throws -> GoToMatch<AXUIElement> {
        waitForModifierRelease(trace)
        let found: GoToMatch<AXUIElement>?
        if dialog.goToAlreadyOpen {
            // 5.2: reuse the sheet the probe saw. No ⌘⇧G, no baseline.
            let reused = poll(every: FinderFolderTuning.pollInterval, for: FinderFolderTuning.goToWaitMax) {
                dialog.locate(baseline: nil)
            }
            trace.note("Go To Folder already open (probe): \(reused == nil ? "not found" : "found")")
            found = reused
        } else {
            // The probe does not scan a standalone panel's children, so it can miss an open sheet:
            // an open one is reused (no ⌘⇧G); the same read of the children gives the baseline.
            let before = dialog.locateOrBaseline()
            if let open = before.match {
                found = open
                trace.note("Go To Folder already open: found before ⌘⇧G")
            } else {
                trace.note("before ⌘⇧G: \(dialog.focusNote(field: nil))")
                guard let baseline = before.baseline else {
                    throw Halt.quiet("cannot read the panel's sheets for the baseline; no key sent")
                }
                guard dialog.isFrontmost() else { throw Halt.quiet("frontmost app changed before ⌘⇧G") }
                EventSynthesis.postChord(JumpKeys.goTo, source: source)
                trace.note("sent ⌘⇧G (baseline: \(baseline.count) sheet(s))")
                found = poll(every: FinderFolderTuning.pollInterval, for: FinderFolderTuning.goToWaitMax) {
                    dialog.locate(baseline: baseline)
                }
            }
        }
        Debug.dump(pid: dialog.pid, root: dialog.panel, label: "go-to", valuesUnder: found?.sheet)
        guard let match = found else {
            let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unknown app"
            throw Halt.loud("Go to Folder did not appear or has no path field (frontmost: \(app)); "
                + "is ⌘⇧G taken by another app?")
        }
        trace.note("Go To Folder sheet by \(match.byIdentifier ? "GoToWindow" : "new-sheet fallback"), "
            + "field by \(fieldRule(match.field, dialog.reader)), field hash \(CFHash(match.field))")
        try focus(match.field, dialog, trace)
        return match
    }

    /// Spec 5.4 step 5.1: waits for the physical modifiers to be let go, then goes on regardless.
    /// Each key's own state is read: `flagsState` follows synthesized events and has Caps Lock.
    private func waitForModifierRelease(_ trace: Trace) {
        let held = { JumpKeys.modifiers.filter { CGEventSource.keyState(.hidSystemState, key: $0) } }
        let released = poll(every: FinderFolderTuning.pollInterval, for: FinderFolderTuning.modifierWaitMax) {
            () -> Bool? in held().isEmpty ? true : nil
        }
        trace.note({ () -> String in
            let outcome = released == nil ? "still held at the limit, going on" : "released"
            let stillHeld = held().map { String($0, radix: 16) }.joined(separator: ",")
            let flags = String(CGEventSource.flagsState(.hidSystemState).rawValue, radix: 16)
            return "modifiers \(outcome): keyState held [\(stillHeld)] (hex), flagsState 0x\(flags)"
        }())
    }

    /// Spec 5.4 step 5.6: the field's own kAXFocused; set once when it does not come by itself.
    private func focus(_ field: AXUIElement, _ dialog: Dialog, _ trace: Trace) throws {
        var focused = waitForFocus(field, dialog.reader, limit: FinderFolderTuning.focusWaitMax)
        if focused == nil {
            let result = AXWrite.setFocused(field).map { "\($0)" } ?? "ok"
            trace.note("path field not focused yet; set kAXFocused: \(result)")
            focused = waitForFocus(field, dialog.reader, limit: FinderFolderTuning.focusAfterSetMax)
        }
        guard focused == true else {
            throw Halt.loud(focused == false ? "the path field disappeared before it got focus"
                                             : "the path field did not get focus")
        }
        trace.note("path field focused")
        Thread.sleep(forTimeInterval: FinderFolderTuning.focusSettle)
    }

    // MARK: - Step 6 and 5.5

    /// Spec 5.4 step 6. `.auto` falls back to pasting (5.5) when the write fails, `.ax` ends the
    /// job instead, and `.paste` skips the write.
    private func sendPath(_ path: String, _ dialog: Dialog, _ match: GoToMatch<AXUIElement>, _ trace: Trace) throws {
        if method != .paste {
            guard dialog.isFrontmost() else { throw Halt.quiet("frontmost app changed before writing") }
            if write(path, into: match.field, dialog.reader, trace) { return }
            guard method == .auto else { throw Halt.loud("writing the path failed (--jump-method=ax)") }
            trace.note("falling back to pasting")
        }
        try paste(path, dialog, match, trace)
    }

    /// Sets kAXValue, then reads it back until it equals the path. A set that ended in
    /// `kAXErrorCannotComplete` may still have landed, so it is read back too.
    private func write(_ path: String, into field: AXUIElement, _ reader: AXElementReader, _ trace: Trace) -> Bool {
        let error = AXWrite.setValue(field, path)
        if let error, error != .timeout {
            trace.note("write: setting AXValue failed (\(error))")
            return false
        }
        let readBack = waitForValue(path, in: field, reader, limit: FinderFolderTuning.writeReadbackMax)
        trace.note("write: set \(error == nil ? "ok" : "timed out"), read back \(describe(readBack))")
        return readBack == true
    }

    /// Spec 5.5. Once `writeTemporary` has replaced the clipboard, the `defer` restores it on
    /// every way out; on success that is right after the field showed the path.
    ///
    /// Pastes only into a field that does not hold the path yet, so a later match can only come
    /// from ⌘V and restoring at once is safe (5.5 step 5). A field that already holds it (Go To
    /// keeps the last path used; a timed-out AX write can land late) needs no paste.
    private func paste(_ path: String, _ dialog: Dialog, _ match: GoToMatch<AXUIElement>, _ trace: Trace) throws {
        if case .value(let text) = dialog.reader.value(match.field), FinderFolder.fieldValueMatches(text, path: path) {
            trace.note("paste: field already holds the path; nothing to paste")
            return
        }
        // 1. Read permission; the clipboard is not touched when denied.
        if PasteboardBackup.isReadDenied() {
            Feedback.noticeOnce(.pasteboardDenied)
            throw Halt.loud("not allowed to read the clipboard; it was not touched")
        }
        trace.note("paste: accessBehavior \(PasteboardBackup.accessBehaviorName())")
        // 2. Backup.
        let snapshot: PasteboardSnapshot
        switch PasteboardBackup.take() {
        case .success(let saved): snapshot = saved
        case .failure(let failure): throw Halt.loud("clipboard backup failed (\(failure)); it was not touched")
        }
        // 3. The backup can take seconds: check everything again before writing anything.
        guard dialog.isFrontmost(), probeDialog(dialog.reader).isDialog,
              dialog.targetCheck(match, value: nil).isSatisfied else {
            throw Halt.quiet("re-check after the clipboard backup failed; nothing written")
        }
        // 4. Temporary write; from here on the user's clipboard must be put back. A copy made since
        // the backup would be overwritten and then lost to the restore (spec 2.3), so not then.
        guard !PasteboardBackup.changed(since: snapshot) else {
            throw Halt.loud("clipboard changed before writing; nothing written")
        }
        let changeCount = PasteboardBackup.writeTemporary(path)
        defer {
            let restored = PasteboardBackup.restore(snapshot, expectedChangeCount: changeCount)
            trace.note("paste: clipboard \(restored ? "restored" : "not restored")")
        }
        // 5. The app must answer, the focus must still be on the field, then ⌘A ⌘V back to back.
        switch dialog.reader.value(match.field) {
        case .failed(let kind):
            throw Halt.loud("the app did not answer before pasting (\(kind))")
        case .value(let text) where FinderFolder.fieldValueMatches(text, path: path):
            trace.note("paste: field already holds the path (late write?); nothing pasted")
            return
        default:
            break
        }
        if let failure = dialog.preKeyFailure(match, value: nil, before: "⌘A ⌘V", trace: trace) {
            let reason = failure == Dialog.frontmostChanged ? "frontmost app changed before ⌘A"
                                                            : "focus check before ⌘A failed (\(failure))"
            throw Halt.quiet(reason + "; nothing pasted")
        }
        EventSynthesis.postChord(JumpKeys.selectAll, source: source)
        EventSynthesis.postChord(JumpKeys.paste, source: source)
        trace.note("paste: sent ⌘A ⌘V")
        var pasted = waitForValue(path, in: match.field, dialog.reader, limit: FinderFolderTuning.pasteConfirmMax)
        if pasted == nil {
            trace.note("paste: not confirmed yet, waiting longer")
            pasted = waitForValue(path, in: match.field, dialog.reader,
                                  limit: FinderFolderTuning.pasteLateMax - FinderFolderTuning.pasteConfirmMax)
        }
        guard pasted == true else {
            throw Halt.loud("pasting the path did not reach the field (\(describe(pasted)))")
        }
        trace.note("paste: confirmed")
    }

    // MARK: - Steps 7–9

    /// Spec 5.4 step 7 (soft): waits for the suggestion list to select the path's row or to show
    /// no selection. Never fails. Then waits `preReturnDelay`.
    private func waitForSuggestions(_ path: String, _ dialog: Dialog, _ match: GoToMatch<AXUIElement>,
                                    _ trace: Trace) {
        let home = NSHomeDirectory()
        var last = SuggestionState.unknown
        let caughtUp = poll(every: FinderFolderTuning.pollInterval, for: FinderFolderTuning.suggestionWaitMax) {
            () -> Bool? in
            last = GoToLocator.suggestion(reader: dialog.reader, sheet: match.sheet)
            switch last {
            case .noSelection: return true
            case .selected(let row):
                return FinderFolder.sameLocation(rowText: row, path: path, home: home) ? true : nil
            case .unknown: return nil
            }
        }
        let outcome: String
        if caughtUp != nil {
            outcome = "caught up (\(last))"
        } else if last == .unknown {
            outcome = "not read"
        } else {
            outcome = "did not catch up (\(last))"
        }
        trace.note("suggestion list \(outcome)")
        Thread.sleep(forTimeInterval: FinderFolderTuning.preReturnDelay)
    }

    /// Spec 5.4 steps 8–9: the step 8 check right before Return (`preKeyFailure` with the path:
    /// the sheet is re-found, the field is focused and is the focused element and holds the path,
    /// then the frontmost pid last; a failure is always logged, naming the part, without a beep),
    /// then wait for the sheet to close. A second Return only after the same full re-check;
    /// failing that, AXPress the sheet's close button.
    private func pressReturn(_ path: String, _ dialog: Dialog, _ match: GoToMatch<AXUIElement>,
                             _ trace: Trace) throws {
        if let failure = dialog.preKeyFailure(match, value: path, before: "Return", trace: trace) {
            throw Halt.logged("no Return: \(failure)")
        }
        EventSynthesis.postChord(JumpKeys.enter, source: source)
        trace.note("sent Return")
        if waitForClose(dialog, match, trace) {
            trace.note("Go To Folder closed")
            return
        }
        if let failure = dialog.preKeyFailure(match, value: path, before: "the second Return", trace: trace) {
            trace.note("not closed yet; re-check failed (\(failure)), no second Return")
        } else {
            EventSynthesis.postChord(JumpKeys.enter, source: source)
            trace.note("not closed yet; re-check passed, sent Return once more")
            if waitForClose(dialog, match, trace) {
                trace.note("Go To Folder closed after the second Return")
                return
            }
        }
        // A sheet that closed just after the wait is a success, not a missing close button.
        let late = dialog.closeCheck(match)
        trace.note("last close check: \(describe(late))")
        if late.closed == true {
            trace.note("Go To Folder closed late")
            return
        }
        guard let button = GoToLocator.closeButton(reader: dialog.reader, sheet: match.sheet) else {
            throw Halt.loud("Go to Folder did not close and has no close button; no key sent")
        }
        if let error = AXWrite.press(button) {
            throw Halt.loud("Go to Folder did not close; pressing its close button failed (\(error))")
        }
        throw Halt.loud("Go to Folder did not close after Return; pressed its close button")
    }

    // MARK: - Polling

    /// Calls `body` at once, then every `interval` seconds until it returns a value; nil once
    /// `limit` seconds have passed (the last call is made at the limit).
    private func poll<T>(every interval: Double, for limit: Double, _ body: () -> T?) -> T? {
        let deadline = Clock.now() + limit
        while true {
            if let value = body() { return value }
            let remaining = deadline - Clock.now()
            if remaining <= 0 { return nil }
            Thread.sleep(forTimeInterval: min(interval, remaining))
        }
    }

    /// true once the field has kAXFocused, false when it is gone, nil at the limit (a timeout
    /// reads as unknown, spec 5.0).
    private func waitForFocus(_ field: AXUIElement, _ reader: AXElementReader, limit: Double) -> Bool? {
        poll(every: FinderFolderTuning.pollInterval, for: limit) { () -> Bool? in
            switch reader.isFocused(field) {
            case .value(true): return true
            case .failed(.gone): return false
            default: return nil
            }
        }
    }

    /// true once the field's value equals `path`, false when it is gone, nil at the limit.
    private func waitForValue(_ path: String, in field: AXUIElement, _ reader: AXElementReader,
                              limit: Double) -> Bool? {
        poll(every: FinderFolderTuning.pollInterval, for: limit) { () -> Bool? in
            switch reader.value(field) {
            case .value(let text) where FinderFolder.fieldValueMatches(text, path: path): return true
            case .failed(.gone): return false
            default: return nil
            }
        }
    }

    /// Spec 5.4 step 9 "closed": `closeCheck` true. Unknown (nil) is not closed. Under `--debug`
    /// each change in the result is noted, with what reading the old elements returned.
    private func waitForClose(_ dialog: Dialog, _ match: GoToMatch<AXUIElement>, _ trace: Trace) -> Bool {
        var noted: CloseCheck?
        let closed = poll(every: FinderFolderTuning.pollInterval, for: FinderFolderTuning.closeWaitMax) {
            () -> Bool? in
            let check = dialog.closeCheck(match)
            if check != noted {
                noted = check
                trace.note("close check: \(describe(check))")
            }
            return check.closed == true ? true : nil
        }
        return closed == true
    }
}

// MARK: - Helpers

/// The dialog found by step 3: W and the candidate panel, used by every later step.
private struct Dialog {
    let reader: AXElementReader
    let window: AXUIElement
    let panel: AXUIElement
    let panelInfo: AXNodeInfo?
    /// Spec 5.4 step 5.4: the new-sheet and lone-text-field fallbacks only for a panel matched
    /// by identifier.
    let allowFallback: Bool
    let goToAlreadyOpen: Bool

    /// The job's app.
    var pid: pid_t { reader.pid }

    func isFrontmost() -> Bool {
        frontmostPid() == pid
    }

    func locate(baseline: [AXUIElement]?) -> GoToMatch<AXUIElement>? {
        GoToLocator.locate(reader: reader, panel: panel, window: window, baseline: baseline,
                           allowFallback: allowFallback)
    }

    /// Before ⌘⇧G: `locate(baseline: nil)`, and when that finds nothing the baseline
    /// (`GoToLocator.sheetChildren`), with one read of the panel's children.
    func locateOrBaseline() -> (match: GoToMatch<AXUIElement>?, baseline: [AXUIElement]?) {
        GoToLocator.locateOrBaseline(reader: reader, panel: panel, window: window, allowFallback: allowFallback)
    }

    /// Spec 5.4 step 9 "closed", with the old elements' read failure.
    func closeCheck(_ match: GoToMatch<AXUIElement>) -> CloseCheck {
        GoToLocator.closeCheck(reader: reader, panel: panel, window: window, match: match)
    }

    /// The sheet is re-found, the field has kAXFocused and is the focused element, and (when
    /// given) it holds `value`; names the part that failed.
    func targetCheck(_ match: GoToMatch<AXUIElement>, value: String?) -> TargetCheck {
        GoToLocator.targetCheck(reader: reader, panel: panel, window: window, match: match,
                                expectedValue: value)
    }

    /// What `preKeyFailure` returns when only the frontmost app changed.
    static let frontmostChanged = "the frontmost app changed"

    /// The pre-key check (spec 5.4 steps 8–9, 5.5 step 5): the focus noted for `--debug` as
    /// "before `key`", then `targetCheck`, then the frontmost pid last. nil when it passed:
    /// the caller then posts the key at once, with nothing in between. Otherwise why not: the
    /// failed part (`describe`), or `frontmostChanged`.
    func preKeyFailure(_ match: GoToMatch<AXUIElement>, value: String?, before key: String,
                       trace: Trace) -> String? {
        trace.note("before \(key): \(focusNote(field: match.field))")
        let check = targetCheck(match, value: value)
        guard check.isSatisfied else { return describe(check) }
        guard isFrontmost() else { return Self.frontmostChanged }
        return nil
    }

    /// For `--debug` (calibration, spec 5.0): the focused element as the pre-key checks read it,
    /// its pid and identifier, and whether it is CFEqual to `field`. Only call it inside a trace note.
    func focusNote(field: AXUIElement?) -> String {
        let focusedFetch = reader.focusedElement()
        guard case .value(let focused) = focusedFetch else { return focusedFetch.debugText("focused element ") }
        let owner = reader.pid(focused).debugText()
        let identifier = reader.info(focused).debugText { $0.identifier ?? "none" }
        let same = field.map { "\(CFEqual(focused, $0))" } ?? "n/a"
        return "focused element pid \(owner) (task \(pid)), id \(identifier), CFEqual to the field \(same)"
    }
}

/// Ends a job early. A loud end beeps and is always logged (spec: "提示音、日志"); a logged one
/// is always logged without a beep (spec 5.4 step 8: "日志"); a quiet one is silent and only
/// traced under `--debug`.
private struct Halt: Error {
    enum Report { case beepAndLog, log, silent }
    let reason: String
    let report: Report

    static func loud(_ reason: String) -> Halt { Halt(reason: reason, report: .beepAndLog) }
    static func logged(_ reason: String) -> Halt { Halt(reason: reason, report: .log) }
    static func quiet(_ reason: String) -> Halt { Halt(reason: reason, report: .silent) }
}

/// `FinderSnapshot.latest()`: the remembered windows and tab bars, and the snapshot's age.
private typealias RememberedFinder = (windows: [ScreenWindow], bars: [TabBar], age: TimeInterval)

/// `--debug` lines of one job, stamped with the milliseconds since it started.
private struct Trace {
    let jobID: Int
    let start = Clock.now()

    func note(_ message: @autoclosure () -> String) {
        guard Debug.enabled else { return }
        let text = message()
        Debug.log("jump \(jobID) +\(Clock.elapsedMs(since: start)) ms: \(text)")
    }
}

/// ANSI virtual key codes (spec 5.4).
private enum JumpKeys {
    static let goTo = Chord(keyCode: KeySymbols.keyNames["g"]!, modifiers: [.cmd, .shift])
    static let selectAll = Chord(keyCode: KeySymbols.keyNames["a"]!, modifiers: [.cmd])
    static let paste = Chord(keyCode: KeySymbols.keyNames["v"]!, modifiers: [.cmd])
    static let enter = Chord(keyCode: KeySymbols.keyNames["return"]!, modifiers: [])
    /// Left and right command, shift, option, control (spec 5.4 step 5.1).
    static let modifiers: [CGKeyCode] = [0x37, 0x36, 0x38, 0x3C, 0x3A, 0x3D, 0x3B, 0x3E]
}

private func frontmostPid() -> pid_t? {
    NSWorkspace.shared.frontmostApplication?.processIdentifier
}

/// For `--debug`: which rule accepted the path field (one extra AX read).
private func fieldRule(_ field: AXUIElement, _ reader: AXElementReader) -> String {
    if case .value(let info) = reader.info(field), info.identifier == AXNames.pathTextField {
        return "PathTextField"
    }
    return "lone-text-field fallback"
}

/// For `--debug`: a close check, with the old sheet's or field's error code (calibration).
private func describe(_ check: CloseCheck) -> String {
    let closed = check.closed.map { $0 ? "closed" : "open" } ?? "unknown"
    let old: String
    switch check.oldElementError {
    case nil: old = "answered"
    case .failure(let code)?: old = "AX error \(code)"
    case let kind?: old = "\(kind)"
    }
    return "\(closed), old sheet/field \(old)"
}

/// For `--debug`: "x,y wxh"; "none" without a rect.
private func rectText(_ rect: AXRect?) -> String {
    guard let rect else { return "none" }
    let text = { (value: Double) in String(format: "%g", value) }
    return "\(text(rect.x)),\(text(rect.y)) \(text(rect.width))x\(text(rect.height))"
}

/// For `--debug`: the previous jump's panel element, read again ("unreadable (gone)" once it closed).
private func previousElementState(_ fetch: AXFetch<AXNodeInfo>) -> String {
    fetch.debugText { _ in "value" }
}

/// The part of the pre-key check that failed, for the log.
private func describe(_ check: TargetCheck) -> String {
    let part: String
    switch check.failed {
    case nil: return "satisfied"
    case .sheet?: part = "the Go To sheet is not found again"
    case .fieldFocus?: part = "the path field does not have kAXFocused"
    case .focusedElement?: part = "the focused element is not the path field"
    case .value?: part = "the path field does not hold the path"
    }
    return check.error.map { "\(part) (read failed: \($0))" } ?? part
}

private func describe(_ outcome: Bool?) -> String {
    switch outcome {
    case true?: return "matches"
    case false?: return "field gone"
    case nil: return "no match in time"
    }
}
