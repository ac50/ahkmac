import Foundation

/// Key decision and in-flight registry for the finder-folder hotkey.
/// Pure state machine; the event-tap glue drives it on the main thread.
public struct FinderFolderGate {
    public struct Entry: Equatable {
        public let jobID: Int
        public var extra: Int
        public let registeredAt: Double
    }
    public struct FollowUp: Equatable {
        public let jobID: Int
        public let step: Int
    }
    public enum KeyDecision: Equatable { case passThrough, swallow, swallowAndCount, probe }
    public enum ProbeAction: Equatable { case passThrough, countOnExisting, startJob(jobID: Int) }

    public private(set) var entries: [Int32: Entry] = [:]
    private var nextJobID = 1
    private let coalesceWindow: Double
    private let watchdog: Double

    public init(coalesceWindow: Double = FinderFolderTuning.coalesceWindow,
                watchdog: Double = FinderFolderTuning.watchdog) {
        self.coalesceWindow = coalesceWindow
        self.watchdog = watchdog
    }

    /// Removes entries older than the watchdog; returns their pids ascending.
    public mutating func expire(now: Double) -> [Int32] {
        let stale = entries.filter { now - $0.value.registeredAt > watchdog }.map { $0.key }.sorted()
        for pid in stale { entries[pid] = nil }
        return stale
    }

    public mutating func onKeyDown(isAutorepeat: Bool, keyHeldSwallowed: Bool, frontIsFinder: Bool,
                                   pid: Int32, now: Double) -> KeyDecision {
        if isAutorepeat { return keyHeldSwallowed ? .swallow : .passThrough }
        if frontIsFinder { return .passThrough }
        if var e = entries[pid], now - e.registeredAt < coalesceWindow {
            e.extra += 1
            entries[pid] = e
            return .swallowAndCount
        }
        return .probe
    }

    public mutating func onProbeResult(isDialog: Bool, pid: Int32, now: Double) -> ProbeAction {
        guard isDialog else { return .passThrough }
        if var e = entries[pid] {
            e.extra += 1
            entries[pid] = e
            return .countOnExisting
        }
        let id = takeJobID()
        entries[pid] = Entry(jobID: id, extra: 0, registeredAt: now)
        return .startJob(jobID: id)
    }

    public mutating func onJobFinished(pid: Int32, jobID: Int, succeeded: Bool, now: Double) -> FollowUp? {
        guard let e = entries[pid], e.jobID == jobID else { return nil }
        entries[pid] = nil
        guard succeeded, e.extra > 0 else { return nil }
        let id = takeJobID()
        entries[pid] = Entry(jobID: id, extra: 0, registeredAt: now)
        return FollowUp(jobID: id, step: e.extra)
    }

    private mutating func takeJobID() -> Int {
        defer { nextJobID += 1 }
        return nextJobID
    }
}
