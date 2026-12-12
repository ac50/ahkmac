import AhkMacCore
import Foundation

/// Spec 5.8, remembered Finder state. While the user works in Finder (a key press, mouse click or
/// left mouse release with Finder frontmost, or switching to Finder), Finder's on-screen windows
/// and tab bars are read once, `finderSnapshotDelay` after the last such event, on a queue of their
/// own. Only the latest non-empty snapshot is kept, in memory. A jump uses it when Finder has no
/// window on the current Space, where the shown tab cannot be read (`FinderOrder.windowsForOrdering`).
final class FinderSnapshot {
    static let shared = FinderSnapshot()

    private let queue: DispatchQueue
    /// Runs `capture()` on `queue`. Created once and armed at the distant future; each activity
    /// moves its one deadline to `finderSnapshotDelay` from then, which drops an earlier one.
    private let timer: DispatchSourceTimer
    private let lock = NSLock()
    /// The latest non-empty snapshot and the uptime of its window list read. Guarded by `lock`.
    private var stored: (windows: [ScreenWindow], bars: [TabBar], at: TimeInterval)?

    private init() {
        let queue = DispatchQueue(label: "ahkmac.finder.snapshot")
        self.queue = queue
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.capture() }
        timer.schedule(deadline: .distantFuture)
        timer.resume()
    }

    /// The one entry point for Finder activity, main thread only: a key press, click or left mouse
    /// release (the event taps) or an app activation (the NSWorkspace observer) counts when
    /// `bundleID`, that of the frontmost or activated app, is Finder's. Static so the bundle check
    /// runs before `shared` is touched: the snapshot (and its timer) only comes into being once
    /// Finder is actually used.
    static func noteActivity(ifFrontBundleID bundleID: String?) {
        if bundleID == FinderFolder.finderBundleID { shared.noteFinderActivity() }
    }

    /// Main thread only (the event-tap callback / NSWorkspace notification). Debounced, trailing:
    /// reschedules the one capture to `FinderFolderTuning.finderSnapshotDelay` from now, dropping
    /// any earlier deadline not yet reached. No window list or AX call here.
    private func noteFinderActivity() {
        dispatchPrecondition(condition: .onQueue(.main))
        // Same leeway the earlier dispatch_after debounce had (10% of the delay).
        timer.schedule(deadline: .now() + FinderFolderTuning.finderSnapshotDelay,
                       leeway: .milliseconds(Int(FinderFolderTuning.finderSnapshotDelay * 100)))
    }

    /// Any thread. Latest non-empty snapshot, or nil.
    func latest() -> (windows: [ScreenWindow], bars: [TabBar], age: TimeInterval)? {
        lock.lock()
        defer { lock.unlock() }
        guard let snapshot = stored else { return nil }
        return (windows: snapshot.windows, bars: snapshot.bars,
                age: Clock.now() - snapshot.at)
    }

    /// On `queue`. An empty on-screen list (Finder gone from this Space, or not running) never
    /// replaces the snapshot, nor does a partial tab-bar read of the same windows
    /// (`FinderOrder.keepsStoredSnapshot`), e.g. one taken while a Space switch slides Finder away.
    /// Only this method writes `stored`.
    private func capture() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let pid = FinderWindowsReader.finderPID() else {
            Debug.log("finder snapshot: Finder is not running; previous snapshot kept")
            return
        }
        let at = Clock.now()
        let windows = FinderWindowsReader.onScreenWindows(pid: pid)
        guard !windows.isEmpty else {
            Debug.log("finder snapshot: no Finder window on screen; previous snapshot kept")
            return
        }
        let read = FinderWindowsReader.tabBars(pid: pid)
        lock.lock()
        let storedBarCount = stored?.bars.count ?? 0
        let keep = FinderOrder.keepsStoredSnapshot(storedNumbers: stored?.windows.map { $0.number },
                                                   storedBarCount: storedBarCount,
                                                   newNumbers: windows.map { $0.number }, newBarCount: read.bars.count)
        if !keep { stored = (windows: windows, bars: read.bars, at: at) }
        lock.unlock()
        if keep {
            Debug.log("finder snapshot: same \(windows.count) window(s) but \(read.bars.count) of \(storedBarCount) "
                + "tab bar(s) read; previous snapshot kept; \(read.note)")
        } else {
            Debug.log("finder snapshot: \(windows.count) window(s), \(read.bars.count) tab bar(s); \(read.note)")
        }
    }
}
