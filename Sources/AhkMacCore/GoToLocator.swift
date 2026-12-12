import Foundation

/// The Go To Folder sheet and its path field (spec 5.4 step 5). `byIdentifier` is true when the
/// sheet carried `GoToWindow`, false for the structural fallback (a new AXSheet of the panel).
public struct GoToMatch<Node> {
    public let sheet: Node
    public let field: Node
    public let byIdentifier: Bool

    public init(sheet: Node, field: Node, byIdentifier: Bool) {
        self.sheet = sheet
        self.field = field
        self.byIdentifier = byIdentifier
    }
}

extension GoToMatch: Equatable where Node: Equatable {}

/// The Go To sheet's suggestion list (spec 5.5 step 7).
public enum SuggestionState: Equatable { case noSelection, selected(String), unknown }

/// The pre-key check of spec 5.4 steps 8–9 and 5.5 steps 3 and 5, naming the first part that
/// was not satisfied, so a refusal can say why.
public struct TargetCheck: Equatable {
    /// In checking order: the sheet re-find, the field's own `kAXFocused`, the focused element
    /// (spec 5.0 read), the field's value.
    public enum Part: Equatable { case sheet, fieldFocus, focusedElement, value }

    /// nil when every part was satisfied.
    public let failed: Part?
    /// Set when `failed` comes from a read that failed rather than from an answer.
    public let error: AXErrorKind?

    public static var satisfied: TargetCheck { TargetCheck(failed: nil) }

    public init(failed: Part?, error: AXErrorKind? = nil) {
        self.failed = failed
        self.error = error
    }

    public var isSatisfied: Bool { failed == nil }
}

/// Spec 5.4 step 9 "closed", with what reading the old sheet and field returned.
public struct CloseCheck: Equatable {
    /// true closed, false still open, nil unknown.
    public let closed: Bool?
    /// The first failure reading the old sheet, then the old field; nil when both answered.
    /// For `--debug`: calibration needs to see what a torn-down bridged element returns.
    public let oldElementError: AXErrorKind?

    public init(closed: Bool?, oldElementError: AXErrorKind?) {
        self.closed = closed
        self.oldElementError = oldElementError
    }
}

/// Spec 5.4 steps 5, 8, 9 and 5.5 steps 3, 7: finds the Go To Folder sheet and its path field,
/// and re-verifies them before every keystroke or write. Those checks treat anything
/// unreadable as not satisfied (spec 5.0).
public enum GoToLocator {
    /// Baseline for the structural fallback (spec 5.4 step 5.3): the panel's AXSheet children.
    /// nil on any call failure.
    public static func sheetChildren<R: AXTreeReader>(reader: R, of panel: R.Node) -> [R.Node]? {
        try? (reader.children(panel).get() ?? []).filter { try info(reader, $0).role == AXNames.sheet }
    }

    /// Spec 5.4 steps 5.4 and 5.5. Callers pass `allowFallback` only for a dialog matched by
    /// panel identifier; it enables both the new-sheet fallback (which also needs `baseline`)
    /// and field rule ③. Any call failure → nil (the caller polls).
    public static func locate<R: AXTreeReader>(reader: R, panel: R.Node, window: R.Node,
                                               baseline: [R.Node]?, allowFallback: Bool) -> GoToMatch<R.Node>? {
        do {
            guard let found = try findSheet(reader, panel, window, baseline: baseline, allowFallback: allowFallback),
                  let field = try pathField(reader, in: found.sheet, allowFallback: allowFallback)
            else { return nil }
            return GoToMatch(sheet: found.sheet, field: field, byIdentifier: found.byIdentifier)
        } catch {
            return nil
        }
    }

    /// Before ⌘⇧G: `locate(baseline: nil)` and, when it finds nothing, `sheetChildren`, with one
    /// read of the panel's children. `match` is what `locate` returns; `baseline` is what
    /// `sheetChildren` returns when `match` is nil, and nil when there is a match (no ⌘⇧G follows).
    public static func locateOrBaseline<R: AXTreeReader>(reader: R, panel: R.Node, window: R.Node, allowFallback: Bool)
        -> (match: GoToMatch<R.Node>?, baseline: [R.Node]?) {
        // `findSheet`'s first candidate. A Go To sheet found there ends `locate`, field or not,
        // and so does a failed read; the children are then read for the baseline only.
        var searchChildren = true
        do {
            if let focused = try focusedGoTo(reader, panel, window) {
                searchChildren = false
                if let field = try pathField(reader, in: focused, allowFallback: allowFallback) {
                    return (GoToMatch(sheet: focused, field: field, byIdentifier: true), nil)
                }
            }
        } catch {
            searchChildren = false
        }
        guard let kids = try? reader.children(panel).get() ?? [] else { return (nil, nil) }
        var sheets: [R.Node] = []
        for kid in kids {
            guard let kidInfo = try? info(reader, kid) else { return (nil, nil) }
            if kidInfo.role == AXNames.sheet { sheets.append(kid) }
            // `findSheet` takes the first GoToWindow child; `locate` ends with that sheet's field.
            if searchChildren, kidInfo.identifier == AXNames.goToWindow {
                searchChildren = false
                if let field = try? pathField(reader, in: kid, allowFallback: allowFallback) {
                    return (GoToMatch(sheet: kid, field: field, byIdentifier: true), nil)
                }
            }
        }
        return (nil, sheets)
    }

    /// Spec 5.4 steps 8–9 and 5.5 steps 3 and 5: the sheet is re-found, the field has
    /// `kAXFocused`, the focused element is the field (same element, or a `PathTextField` of the
    /// field's process) and, when given, the field still holds `expectedValue`. Any missing or
    /// failed read is not satisfied; the result names the first part that failed.
    public static func targetCheck<R: AXTreeReader>(reader: R, panel: R.Node, window: R.Node,
                                                    match: GoToMatch<R.Node>, expectedValue: String?) -> TargetCheck {
        var part = TargetCheck.Part.sheet
        do {
            guard try stillPresent(reader, panel, window, match) else { return TargetCheck(failed: part) }
            part = .fieldFocus
            guard try reader.isFocused(match.field).get() == true else { return TargetCheck(failed: part) }
            part = .focusedElement
            guard try focusIsOn(reader, match.field) else { return TargetCheck(failed: part) }
            guard let expectedValue else { return .satisfied }
            part = .value
            guard let value = try reader.value(match.field).get(),
                  FinderFolder.fieldValueMatches(value, path: expectedValue)
            else { return TargetCheck(failed: part) }
            return .satisfied
        } catch let failure as AXReadError {
            return TargetCheck(failed: part, error: failure.kind)
        } catch {
            return TargetCheck(failed: part)
        }
    }

    /// Spec 5.4 step 9 "closed": the sheet or field is gone (`kAXErrorInvalidUIElement`), or the
    /// re-find no longer finds the sheet; `closed` is nil when unknown (the re-find itself failed).
    /// Any other failure than `.gone` on the old sheet or field (a timeout does not count as
    /// closed; a torn-down bridged element may not report InvalidUIElement) leaves the answer to
    /// the re-find, which reads only live elements.
    public static func closeCheck<R: AXTreeReader>(reader: R, panel: R.Node, window: R.Node,
                                                   match: GoToMatch<R.Node>) -> CloseCheck {
        var failures: [AXErrorKind] = []
        for node in [match.sheet, match.field] {
            if case .failed(let kind) = reader.info(node) { failures.append(kind) }
        }
        if failures.contains(.gone) { return CloseCheck(closed: true, oldElementError: .gone) }
        let present = try? stillPresent(reader, panel, window, match)
        return CloseCheck(closed: present.map { !$0 }, oldElementError: failures.first)
    }

    /// Spec 5.5 step 7: the first AXTable/AXOutline in the sheet, its first selected row, and
    /// the value of the first AXStaticText in that row.
    public static func suggestion<R: AXTreeReader>(reader: R, sheet: R.Node) -> SuggestionState {
        do {
            let isList: (AXNodeInfo) -> Bool = { $0.role == AXNames.table || $0.role == AXNames.outline }
            guard let list = try walk(reader, below: sheet, stopAt: isList).hit else { return .unknown }
            guard let row = try reader.selectedRows(list).get()?.first else { return .noSelection }
            guard let text = try walk(reader, below: row, stopAt: { $0.role == AXNames.staticText }).hit,
                  let value = try reader.value(text).get()
            else { return .unknown }
            return .selected(value)
        } catch {
            return .unknown
        }
    }

    /// Spec 5.4 step 9: the sheet's `CloseButton`, else its only AXButton, else nil.
    public static func closeButton<R: AXTreeReader>(reader: R, sheet: R.Node) -> R.Node? {
        guard let found = try? walk(reader, below: sheet, stopAt: { $0.identifier == AXNames.closeButton })
        else { return nil }
        if let hit = found.hit { return hit }
        let buttons = found.visited.filter { $0.info.role == AXNames.button }
        return buttons.count == 1 ? buttons[0].node : nil
    }

    // MARK: - Sheet

    /// Spec 5.4 step 5.4. Candidates: the app's focused window, then the panel's children.
    /// A `GoToWindow` sheet must sit within `parentHops` AXParent hops of the panel or W (the
    /// panel's children trivially do). Without one, and only with `allowFallback` and a
    /// baseline, the first AXSheet child of the panel absent from the baseline.
    private static func findSheet<R: AXTreeReader>(_ r: R, _ panel: R.Node, _ window: R.Node, baseline: [R.Node]?,
                                                   allowFallback: Bool) throws -> (sheet: R.Node, byIdentifier: Bool)? {
        if let focused = try focusedGoTo(r, panel, window) { return (sheet: focused, byIdentifier: true) }
        var fresh: R.Node?
        for kid in try r.children(panel).get() ?? [] {
            let kidInfo = try info(r, kid)
            if kidInfo.identifier == AXNames.goToWindow { return (sheet: kid, byIdentifier: true) }
            if fresh == nil, kidInfo.role == AXNames.sheet, let baseline,
               !baseline.contains(where: { r.isSame($0, kid) }) {
                fresh = kid
            }
        }
        guard allowFallback, let fresh else { return nil }
        return (sheet: fresh, byIdentifier: false)
    }

    /// The app's focused window when it is a `GoToWindow` sheet within `parentHops` of the panel or W.
    private static func focusedGoTo<R: AXTreeReader>(_ r: R, _ panel: R.Node, _ window: R.Node) throws -> R.Node? {
        guard let focused = try r.focusedWindow().get(),
              try info(r, focused).identifier == AXNames.goToWindow,
              try isUnder(r, focused, panel, window)
        else { return nil }
        return focused
    }

    private static func isUnder<R: AXTreeReader>(_ r: R, _ node: R.Node, _ panel: R.Node,
                                                 _ window: R.Node) throws -> Bool {
        var current = node
        for _ in 0..<FinderFolderTuning.parentHops {
            guard let up = try r.parent(current).get() else { return false }
            if r.isSame(up, panel) || r.isSame(up, window) { return true }
            current = up
        }
        return false
    }

    /// Re-find (spec 5.4 step 9): an identified match needs some `GoToWindow` sheet (CFEqual
    /// across reads is not reliable, spec 5.0); a structural match needs its sheet still among
    /// the panel's children.
    private static func stillPresent<R: AXTreeReader>(_ r: R, _ panel: R.Node, _ window: R.Node,
                                                      _ match: GoToMatch<R.Node>) throws -> Bool {
        if match.byIdentifier {
            return try findSheet(r, panel, window, baseline: nil, allowFallback: false) != nil
        }
        return try (r.children(panel).get() ?? []).contains { r.isSame($0, match.sheet) }
    }

    // MARK: - Field

    /// Spec 5.4 step 5.5, in order: ① `saveAsNameTextField` never; ② `PathTextField`, any
    /// role/subrole; ③ with `allowFallback`, the only AXTextField/AXComboBox that is not a search
    /// field (the name field counts towards "only", and is still never accepted); ④ nothing else.
    /// Only the sheet's own subtree is searched.
    private static func pathField<R: AXTreeReader>(_ r: R, in sheet: R.Node, allowFallback: Bool) throws -> R.Node? {
        let found = try walk(r, below: sheet, stopAt: { $0.identifier == AXNames.pathTextField })
        if let hit = found.hit { return hit }
        guard allowFallback else { return nil }
        let plain = found.visited.filter { isPlainTextField($0.info) }
        guard plain.count == 1, plain[0].info.identifier != AXNames.saveAsNameTextField else { return nil }
        return plain[0].node
    }

    private static func isPlainTextField(_ info: AXNodeInfo) -> Bool {
        (info.role == AXNames.textField || info.role == AXNames.comboBox) && info.subrole != AXNames.searchField
    }

    /// Spec 5.0 focused element: the same element as `field`, or a `PathTextField` owned by the
    /// same process as `field` (another app's Go To field must not count). A pid that cannot be
    /// read is not a match.
    private static func focusIsOn<R: AXTreeReader>(_ r: R, _ field: R.Node) throws -> Bool {
        guard let focused = try r.focusedElement().get() else { return false }
        if r.isSame(focused, field) { return true }
        guard try info(r, focused).identifier == AXNames.pathTextField,
              let focusedPid = try r.pid(focused).get(),
              let fieldPid = try r.pid(field).get()
        else { return false }
        return focusedPid == fieldPid
    }

    // MARK: - Reads

    private struct Walk<Node> {
        var visited: [(node: Node, info: AXNodeInfo)] = []
        /// The node that satisfied `stopAt` (also the last of `visited`).
        var hit: Node?
    }

    /// Breadth-first over `root`'s descendants (not `root` itself), at most `goToSearchDepth`
    /// levels and `goToSearchNodes` nodes; stops at the first node satisfying `stopAt`.
    private static func walk<R: AXTreeReader>(_ r: R, below root: R.Node,
                                              stopAt: (AXNodeInfo) -> Bool) throws -> Walk<R.Node> {
        var result = Walk<R.Node>()
        var level = [root]
        for _ in 0..<FinderFolderTuning.goToSearchDepth {
            var next: [R.Node] = []
            for parent in level {
                guard result.visited.count < FinderFolderTuning.goToSearchNodes else { return result }
                for child in try r.children(parent).get() ?? [] {
                    guard result.visited.count < FinderFolderTuning.goToSearchNodes else { return result }
                    let childInfo = try info(r, child)
                    result.visited.append((node: child, info: childInfo))
                    if stopAt(childInfo) {
                        result.hit = child
                        return result
                    }
                    next.append(child)
                }
            }
            level = next
        }
        return result
    }

    /// A node whose info is missing altogether reads as all-nil attributes; throws `AXReadError`
    /// on a call failure, like every `get()` here.
    private static func info<R: AXTreeReader>(_ r: R, _ node: R.Node) throws -> AXNodeInfo {
        try r.info(node).get() ?? AXNodeInfo()
    }
}
