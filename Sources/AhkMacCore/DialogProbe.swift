import Foundation

/// Which judgement rule of spec 5.2 matched (`matchedBy`).
public enum DialogMatch: String, Equatable { case identifier, sheetRole, dialogSubrole }

/// Why the probe ended. Only `.dialog` swallows the key; every other reason passes it through.
public enum ProbeReason: Equatable { case dialog(DialogMatch), notDialog, timedOut, budgetExceeded, failed(Int32) }

/// Result of one probe. When the probe stopped early, the node fields hold what had been read.
public struct ProbeOutcome<Node> {
    public let reason: ProbeReason
    /// W after rule 1's AXParent replacement, when reached.
    public let window: Node?
    public let windowInfo: AXNodeInfo?
    public let candidate: Node?
    public let candidateInfo: AXNodeInfo?
    public let goToAlreadyOpen: Bool
    /// Reader calls actually made.
    public let calls: Int

    public var isDialog: Bool {
        if case .dialog = reason { return true }
        return false
    }
}

/// Spec 5.2 dialog detection. Runs synchronously in the event-tap callback, so the budget is
/// checked before every reader call and any call failure stops the probe (spec 5.0).
public enum DialogProbe {
    public static func run<R: AXTreeReader>(reader: R, now: () -> Double, budget: Double,
                                            osMajor: Int, identifierOnlyFromMajor: Int?) -> ProbeOutcome<R.Node> {
        let identifierOnly = identifierOnlyFromMajor.map { osMajor >= $0 } ?? false
        return withoutActuallyEscaping(now) { escapableNow in
            var probe = Probe(reader: reader, now: escapableNow, budget: budget)
            return probe.outcome(identifierOnly: identifierOnly)
        }
    }
}

private struct Stop: Error { let reason: ProbeReason }

private struct Probe<R: AXTreeReader> {
    let reader: R
    let now: () -> Double
    let start: Double
    let budget: Double
    var calls = 0
    var window: R.Node?
    var windowInfo: AXNodeInfo?
    var candidate: R.Node?
    var candidateInfo: AXNodeInfo?
    var goToAlreadyOpen = false

    init(reader: R, now: @escaping () -> Double, budget: Double) {
        self.reader = reader
        self.now = now
        self.budget = budget
        start = now()
    }

    mutating func outcome(identifierOnly: Bool) -> ProbeOutcome<R.Node> {
        let reason: ProbeReason
        do {
            reason = try detect(identifierOnly: identifierOnly)
        } catch {
            reason = (error as? Stop)?.reason ?? .failed(AXErrorCodes.failure)
        }
        return ProbeOutcome(reason: reason, window: window, windowInfo: windowInfo,
                            candidate: candidate, candidateInfo: candidateInfo,
                            goToAlreadyOpen: goToAlreadyOpen, calls: calls)
    }

    private mutating func detect(identifierOnly: Bool) throws -> ProbeReason {
        // W: focused window; main window when there is none (sandboxed apps showing a sheet).
        var found = try fetch { $0.focusedWindow() }
        if found == nil { found = try fetch { $0.mainWindow() } }
        guard var w = found else { return .notDialog }
        window = w
        var wInfo = try info(w)
        windowInfo = wInfo

        // Rule 1: the Go To sheet itself is focused; its parent becomes W.
        if wInfo.identifier == AXNames.goToWindow {
            goToAlreadyOpen = true
            guard let parent = try fetch({ $0.parent(w) }) else { return .notDialog }
            w = parent
            window = parent
            windowInfo = nil
            wInfo = try info(parent)
            windowInfo = wInfo
        }

        // Rule 2: W is itself a panel. Rule 3: a sheet among W's children. Rule 4: W.
        var (c, cInfo) = (w, wInfo)
        if !Self.hasPanelIdentifier(wInfo) && wInfo.role != AXNames.sheet,
           let sheet = try sheetChild(of: w) {
            (c, cInfo) = sheet
        }
        candidate = c
        candidateInfo = cInfo

        if Self.hasPanelIdentifier(cInfo) { return .dialog(.identifier) }
        if identifierOnly { return .notDialog }
        if cInfo.role == AXNames.sheet { return .dialog(.sheetRole) }
        if wInfo.subrole == AXNames.dialog { return .dialog(.dialogSubrole) }
        return .notDialog
    }

    /// Rule 3: the first AXSheet among W's first `maxChildren` children; GoToWindow children
    /// only set `goToAlreadyOpen`. A sheet without a panel identifier yields to a
    /// panel-identified AXSheet among its first `maxGrandchildren` children.
    private mutating func sheetChild(of w: R.Node) throws -> (R.Node, AXNodeInfo)? {
        let kids = try fetch { $0.children(w) } ?? []
        for kid in kids.prefix(FinderFolderTuning.maxChildren) {
            let kInfo = try info(kid)
            if kInfo.identifier == AXNames.goToWindow {
                goToAlreadyOpen = true
                continue
            }
            guard kInfo.role == AXNames.sheet else { continue }
            if Self.hasPanelIdentifier(kInfo) { return (kid, kInfo) }
            let inner = try fetch { $0.children(kid) } ?? []
            for g in inner.prefix(FinderFolderTuning.maxGrandchildren) {
                let gInfo = try info(g)
                if gInfo.role == AXNames.sheet && Self.hasPanelIdentifier(gInfo) { return (g, gInfo) }
            }
            return (kid, kInfo)
        }
        return nil
    }

    /// A node whose info is missing altogether reads as all-nil attributes.
    private mutating func info(_ node: R.Node) throws -> AXNodeInfo {
        try fetch { $0.info(node) } ?? AXNodeInfo()
    }

    /// One budgeted reader call: the value, nil when missing; throws `Stop` when over budget
    /// (the call is not made) or when the call fails.
    private mutating func fetch<T>(_ read: (R) -> AXFetch<T>) throws -> T? {
        if now() - start > budget { throw Stop(reason: .budgetExceeded) }
        calls += 1
        do {
            return try read(reader).get()
        } catch let failure as AXReadError {
            throw Stop(reason: Self.reason(failure.kind))
        }
    }

    /// Why a failed call stops the probe. `.missing` never arrives: `AXFetch.failed` does not carry it.
    private static func reason(_ kind: AXErrorKind) -> ProbeReason {
        switch kind {
        case .timeout: return .timedOut
        case .gone: return .failed(AXErrorCodes.invalidUIElement)
        case .failure(let code): return .failed(code)
        case .missing: return .failed(AXErrorCodes.noValue)
        }
    }

    private static func hasPanelIdentifier(_ info: AXNodeInfo) -> Bool {
        info.identifier == AXNames.openPanel || info.identifier == AXNames.savePanel
    }
}
