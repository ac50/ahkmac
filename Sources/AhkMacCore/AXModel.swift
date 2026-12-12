import Foundation

/// Spec 5.0 error classes. `.missing` = attribute absent (keep judging);
/// everything else is a call failure.
public enum AXErrorKind: Equatable { case missing, timeout, gone, failure(Int32) }

/// Raw `AXError` codes (ApplicationServices values; Core may not import it).
public enum AXErrorCodes {
    public static let success: Int32 = 0
    public static let failure: Int32 = -25200
    public static let invalidUIElement: Int32 = -25202
    public static let cannotComplete: Int32 = -25204
    public static let attributeUnsupported: Int32 = -25205
    public static let noValue: Int32 = -25212

    /// nil for success.
    public static func classify(_ code: Int32) -> AXErrorKind? {
        switch code {
        case success: return nil
        case noValue, attributeUnsupported: return .missing
        case cannotComplete: return .timeout
        case invalidUIElement: return .gone
        default: return .failure(code)
        }
    }
}

/// One AX read. `.failed` never carries `.missing`: readers report absence as `.missing`.
public enum AXFetch<T> { case value(T), missing, failed(AXErrorKind) }

extension AXFetch: Equatable where T: Equatable {}

/// A failed AX read, as `AXFetch.get()` throws it.
public struct AXReadError: Error { public let kind: AXErrorKind }

extension AXFetch {
    /// The value; nil when missing; throws `AXReadError` when the read failed.
    public func get() throws -> T? {
        switch self {
        case .value(let value): return value
        case .missing: return nil
        case .failed(let kind): throw AXReadError(kind: kind)
        }
    }

    /// The read for a raw `AXError` code: `.missing` for absent attributes (and, defensively, for
    /// success), `.failed` otherwise.
    public static func fromError(_ code: Int32) -> AXFetch {
        guard let kind = AXErrorCodes.classify(code), kind != .missing else { return .missing }
        return .failed(kind)
    }

    /// Applies `transform` to the value; `.missing` and `.failed` pass through.
    public func flatMap<U>(_ transform: (T) -> AXFetch<U>) -> AXFetch<U> {
        switch self {
        case .value(let value): return transform(value)
        case .missing: return .missing
        case .failed(let kind): return .failed(kind)
        }
    }
}

public struct AXRect: Equatable {
    public let x, y, width, height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// role/subrole/identifier/title/frame of one element; absent attributes are nil.
public struct AXNodeInfo: Equatable {
    public var role, subrole, identifier, title: String?
    public var frame: AXRect?

    public init(role: String? = nil, subrole: String? = nil, identifier: String? = nil,
                title: String? = nil, frame: AXRect? = nil) {
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.title = title
        self.frame = frame
    }
}

/// Read access to the frontmost app's AX tree. The glue implements it over AXUIElement;
/// tests use an in-memory fake. Every method except `isSame` is one AX call.
public protocol AXTreeReader {
    associatedtype Node
    /// The target app's focused window.
    func focusedWindow() -> AXFetch<Node>
    func mainWindow() -> AXFetch<Node>
    /// Spec 5.0: system-wide focused element first, the app's as fallback.
    func focusedElement() -> AXFetch<Node>
    func info(_ node: Node) -> AXFetch<AXNodeInfo>
    func parent(_ node: Node) -> AXFetch<Node>
    func children(_ node: Node) -> AXFetch<[Node]>
    func selectedRows(_ node: Node) -> AXFetch<[Node]>
    func value(_ node: Node) -> AXFetch<String>
    func isFocused(_ node: Node) -> AXFetch<Bool>
    /// The process that owns `node`; a bridged open/save panel element reports the host pid (spec 5.0).
    func pid(_ node: Node) -> AXFetch<Int32>
    func isSame(_ a: Node, _ b: Node) -> Bool
}

/// Identifier, role and subrole strings.
public enum AXNames {
    public static let openPanel = "open-panel", savePanel = "save-panel", goToWindow = "GoToWindow",
        pathTextField = "PathTextField", saveAsNameTextField = "saveAsNameTextField", closeButton = "CloseButton",
        sheet = "AXSheet", textField = "AXTextField", comboBox = "AXComboBox", button = "AXButton",
        table = "AXTable", outline = "AXOutline", staticText = "AXStaticText",
        dialog = "AXDialog", searchField = "AXSearchField"
}

/// What identifies a dialog across presses, for cycling (spec 5.0 "元素同一性").
public struct DialogIdentity: Equatable {
    public let pid: Int32
    public let identifier: String?
    public let role: String?
    public let frame: AXRect?

    public init(pid: Int32, identifier: String?, role: String?, frame: AXRect?) {
        self.pid = pid
        self.identifier = identifier
        self.role = role
        self.frame = frame
    }

    /// Same dialog when CFEqual says so. Otherwise a different dialog when the previous
    /// element reads as gone (the previous dialog closed, so this one was reopened, even in
    /// the same place); else when pid/identifier/role/frame all match (frame present) and
    /// the last jump was less than `sameDialogWindow` seconds ago.
    public static func isSameDialog(cfEqual: Bool, previous: DialogIdentity, current: DialogIdentity,
                                    secondsSinceLastJump: Double, previousGone: Bool) -> Bool {
        if cfEqual { return true }
        if previousGone { return false }
        return previous == current && current.frame != nil
            && secondsSinceLastJump < FinderFolderTuning.sameDialogWindow
    }
}
