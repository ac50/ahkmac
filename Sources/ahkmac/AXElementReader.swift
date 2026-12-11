import AhkMacCore
import ApplicationServices
import Foundation

/// `AXTreeReader` over live AXUIElements of one app (spec 5.0). Every AX error goes
/// through `AXErrorCodes.classify`; a successful read of a NULL or unexpected-type
/// value is `.missing`.
struct AXElementReader: AXTreeReader {
    let pid: pid_t
    let app: AXUIElement

    init(pid: pid_t) {
        self.pid = pid
        self.app = AXUIElementCreateApplication(pid)
    }

    /// From the app element only, never system-wide: another app's window must not count.
    func focusedWindow() -> AXFetch<AXUIElement> {
        Self.copy(app, kAXFocusedWindowAttribute).then(Self.element)
    }

    func mainWindow() -> AXFetch<AXUIElement> {
        Self.copy(app, kAXMainWindowAttribute).then(Self.element)
    }

    /// The open/save panel lives in another process, so the system-wide focus is read
    /// first; the app element is the fallback when that is missing or fails.
    func focusedElement() -> AXFetch<AXUIElement> {
        let systemWide = Self.copy(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute).then(Self.element)
        if case .value = systemWide { return systemWide }
        return Self.copy(app, kAXFocusedUIElementAttribute).then(Self.element)
    }

    private static let infoAttributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute,
                                         kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute]

    /// One batched call (options 0, so one bad attribute does not hide the others);
    /// a missing entry leaves its field nil, any other per-entry error fails the read.
    func info(_ node: AXUIElement) -> AXFetch<AXNodeInfo> {
        var values: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(node, Self.infoAttributes as CFArray,
                                                         AXCopyMultipleAttributeOptions(rawValue: 0), &values)
        guard err == .success else { return Self.fetchError(Int32(err.rawValue)) }
        let raw: AnyObject? = values
        let items = raw as? [AnyObject] ?? []
        var entries: [AnyObject?] = []
        for index in Self.infoAttributes.indices {
            switch Self.entry(index < items.count ? items[index] : nil) {
            case .value(let object): entries.append(object)
            case .missing: entries.append(nil)
            case .failed(let kind): return .failed(kind)
            }
        }
        var info = AXNodeInfo(role: entries[0] as? String, subrole: entries[1] as? String,
                              identifier: entries[2] as? String, title: entries[3] as? String)
        if let position = entries[4].flatMap(Self.point), let size = entries[5].flatMap(Self.size) {
            info.frame = AXRect(x: Double(position.x), y: Double(position.y),
                                width: Double(size.width), height: Double(size.height))
        }
        return .value(info)
    }

    func parent(_ node: AXUIElement) -> AXFetch<AXUIElement> {
        Self.copy(node, kAXParentAttribute).then(Self.element)
    }

    func children(_ node: AXUIElement) -> AXFetch<[AXUIElement]> {
        Self.copy(node, kAXChildrenAttribute).then(Self.elements)
    }

    func selectedRows(_ node: AXUIElement) -> AXFetch<[AXUIElement]> {
        Self.copy(node, kAXSelectedRowsAttribute).then(Self.elements)
    }

    func value(_ node: AXUIElement) -> AXFetch<String> {
        Self.copy(node, kAXValueAttribute).then { object in
            guard let text = object as? String else { return .missing }
            return .value(text)
        }
    }

    func isFocused(_ node: AXUIElement) -> AXFetch<Bool> {
        Self.copy(node, kAXFocusedAttribute).then { object in
            guard let number = object as? NSNumber else { return .missing }
            return .value(number.boolValue)
        }
    }

    func pid(_ node: AXUIElement) -> AXFetch<Int32> {
        var owner: pid_t = 0
        let err = AXUIElementGetPid(node, &owner)
        guard err == .success else { return Self.fetchError(Int32(err.rawValue)) }
        return .value(owner)
    }

    func isSame(_ a: AXUIElement, _ b: AXUIElement) -> Bool {
        CFEqual(a, b)
    }

    // MARK: - Helpers

    private static func copy(_ element: AXUIElement, _ attribute: String) -> AXFetch<AnyObject> {
        var raw: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &raw)
        guard err == .success else { return fetchError(Int32(err.rawValue)) }
        guard let raw else { return .missing }
        return .value(raw)
    }

    /// `.missing` for absent attributes (and, defensively, for success), `.failed` otherwise.
    private static func fetchError<T>(_ code: Int32) -> AXFetch<T> {
        guard let kind = AXErrorCodes.classify(code), kind != .missing else { return .missing }
        return .failed(kind)
    }

    /// One entry of a CopyMultipleAttributeValues result: errors arrive as AXValues.
    private static func entry(_ object: AnyObject?) -> AXFetch<AnyObject> {
        guard let object else { return .missing }
        guard let value = axValue(object, .axError) else { return .value(object) }
        var code: Int32 = AXErrorCodes.failure
        _ = AXValueGetValue(value, .axError, &code)
        return fetchError(code)
    }

    private static func axValue(_ object: AnyObject, _ type: AXValueType) -> AXValue? {
        guard CFGetTypeID(object) == AXValueGetTypeID() else { return nil }
        let value = object as! AXValue
        return AXValueGetType(value) == type ? value : nil
    }

    private static func point(_ object: AnyObject) -> CGPoint? {
        var point = CGPoint.zero
        guard let value = axValue(object, .cgPoint), AXValueGetValue(value, .cgPoint, &point) else { return nil }
        return point
    }

    private static func size(_ object: AnyObject) -> CGSize? {
        var size = CGSize.zero
        guard let value = axValue(object, .cgSize), AXValueGetValue(value, .cgSize, &size) else { return nil }
        return size
    }

    private static func element(_ object: AnyObject) -> AXFetch<AXUIElement> {
        guard CFGetTypeID(object) == AXUIElementGetTypeID() else { return .missing }
        return .value(object as! AXUIElement)
    }

    private static func elements(_ object: AnyObject) -> AXFetch<[AXUIElement]> {
        guard let items = object as? [AnyObject] else { return .missing }
        return .value(items.compactMap { item in
            CFGetTypeID(item) == AXUIElementGetTypeID() ? (item as! AXUIElement) : nil
        })
    }
}

private extension AXFetch {
    func then<U>(_ transform: (T) -> AXFetch<U>) -> AXFetch<U> {
        switch self {
        case .value(let value): return transform(value)
        case .missing: return .missing
        case .failed(let kind): return .failed(kind)
        }
    }
}

/// AX writes. Each returns nil on success, otherwise the classified error kind.
enum AXWrite {
    /// Spec 5.0: a timeout set on the system-wide element caps every AX call of this
    /// process; one set on a specific element applies to that element only.
    static func setGlobalTimeout(_ seconds: Float) {
        let err = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), seconds)
        if err != .success { log("cannot set the accessibility timeout (AXError \(err.rawValue))") }
    }

    static func setTimeout(_ element: AXUIElement, _ seconds: Float) {
        _ = AXUIElementSetMessagingTimeout(element, seconds)
    }

    static func setValue(_ element: AXUIElement, _ text: String) -> AXErrorKind? {
        classify(AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString))
    }

    static func setFocused(_ element: AXUIElement) -> AXErrorKind? {
        classify(AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue))
    }

    static func press(_ element: AXUIElement) -> AXErrorKind? {
        classify(AXUIElementPerformAction(element, kAXPressAction as CFString))
    }

    private static func classify(_ err: AXError) -> AXErrorKind? {
        AXErrorCodes.classify(Int32(err.rawValue))
    }
}
