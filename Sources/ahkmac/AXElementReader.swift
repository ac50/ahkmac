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
        Self.copy(app, kAXFocusedWindowAttribute).flatMap(Self.element)
    }

    func mainWindow() -> AXFetch<AXUIElement> {
        Self.copy(app, kAXMainWindowAttribute).flatMap(Self.element)
    }

    /// The open/save panel lives in another process, so the system-wide focus is read
    /// first; the app element is the fallback when that is missing or fails.
    func focusedElement() -> AXFetch<AXUIElement> {
        let systemWide = Self.copy(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute).flatMap(Self.element)
        if case .value = systemWide { return systemWide }
        return Self.copy(app, kAXFocusedUIElementAttribute).flatMap(Self.element)
    }

    private static let infoAttributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute,
                                         kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute]

    /// One batched call (`batch`): a missing entry leaves its field nil, any other per-entry
    /// error fails the read.
    func info(_ node: AXUIElement) -> AXFetch<AXNodeInfo> {
        Self.batch(node, Self.infoAttributes).flatMap { entries in
            var info = AXNodeInfo(role: entries[0] as? String, subrole: entries[1] as? String,
                                  identifier: entries[2] as? String, title: entries[3] as? String)
            if let position = entries[4].flatMap(Self.point), let size = entries[5].flatMap(Self.size) {
                info.frame = AXRect(CGRect(origin: position, size: size))
            }
            return .value(info)
        }
    }

    func parent(_ node: AXUIElement) -> AXFetch<AXUIElement> {
        Self.copy(node, kAXParentAttribute).flatMap(Self.element)
    }

    func children(_ node: AXUIElement) -> AXFetch<[AXUIElement]> {
        Self.copy(node, kAXChildrenAttribute).flatMap(Self.elements)
    }

    func selectedRows(_ node: AXUIElement) -> AXFetch<[AXUIElement]> {
        Self.copy(node, kAXSelectedRowsAttribute).flatMap(Self.elements)
    }

    func value(_ node: AXUIElement) -> AXFetch<String> {
        Self.copy(node, kAXValueAttribute).flatMap { object in
            guard let text = object as? String else { return .missing }
            return .value(text)
        }
    }

    func isFocused(_ node: AXUIElement) -> AXFetch<Bool> {
        Self.copy(node, kAXFocusedAttribute).flatMap { object in
            guard let number = object as? NSNumber else { return .missing }
            return .value(number.boolValue)
        }
    }

    func pid(_ node: AXUIElement) -> AXFetch<Int32> {
        var owner: pid_t = 0
        let err = AXUIElementGetPid(node, &owner)
        guard err == .success else { return .fromError(Int32(err.rawValue)) }
        return .value(owner)
    }

    func isSame(_ a: AXUIElement, _ b: AXUIElement) -> Bool {
        CFEqual(a, b)
    }

    // MARK: - Helpers (also used by `FinderWindowsReader`)

    /// One attribute (spec 5.0).
    static func copy(_ element: AXUIElement, _ attribute: String) -> AXFetch<AnyObject> {
        var raw: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &raw)
        guard err == .success else { return .fromError(Int32(err.rawValue)) }
        guard let raw else { return .missing }
        return .value(raw)
    }

    /// One batched call (options 0, so one bad attribute does not hide the others), one entry
    /// per attribute: a missing entry is nil, any other per-entry error fails the read.
    static func batch(_ element: AXUIElement, _ attributes: [String]) -> AXFetch<[AnyObject?]> {
        var values: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray,
                                                         AXCopyMultipleAttributeOptions(rawValue: 0), &values)
        guard err == .success else { return .fromError(Int32(err.rawValue)) }
        let raw: AnyObject? = values
        let items = raw as? [AnyObject] ?? []
        var entries: [AnyObject?] = []
        for index in attributes.indices {
            switch entry(index < items.count ? items[index] : nil) {
            case .value(let object): entries.append(object)
            case .missing: entries.append(nil)
            case .failed(let kind): return .failed(kind)
            }
        }
        return .value(entries)
    }

    /// The AXUIElements of an array value; `.missing` when the value is not an array.
    static func elements(_ object: AnyObject) -> AXFetch<[AXUIElement]> {
        guard let items = object as? [AnyObject] else { return .missing }
        return .value(items.compactMap { item in
            CFGetTypeID(item) == AXUIElementGetTypeID() ? (item as! AXUIElement) : nil
        })
    }

    /// The CGPoint of an AXValue holding one.
    static func point(_ object: AnyObject) -> CGPoint? {
        var point = CGPoint.zero
        guard let value = axValue(object, .cgPoint), AXValueGetValue(value, .cgPoint, &point) else { return nil }
        return point
    }

    /// One entry of a CopyMultipleAttributeValues result: errors arrive as AXValues.
    private static func entry(_ object: AnyObject?) -> AXFetch<AnyObject> {
        guard let object else { return .missing }
        guard let value = axValue(object, .axError) else { return .value(object) }
        var code: Int32 = AXErrorCodes.failure
        _ = AXValueGetValue(value, .axError, &code)
        return .fromError(code)
    }

    private static func axValue(_ object: AnyObject, _ type: AXValueType) -> AXValue? {
        guard CFGetTypeID(object) == AXValueGetTypeID() else { return nil }
        let value = object as! AXValue
        return AXValueGetType(value) == type ? value : nil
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
}

/// Spec 5.2 probe with its budget: the press (`Remapper`) and the jump's re-checks
/// (`FinderJumper`) run this same one.
func probeDialog(_ reader: AXElementReader) -> ProbeOutcome<AXUIElement> {
    DialogProbe.run(reader: reader, now: Clock.now,
                    budget: FinderFolderTuning.probeBudget,
                    osMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
                    identifierOnlyFromMajor: FinderFolderTuning.identifierOnlyFromMajor)
}

extension AXRect {
    /// The rect's origin and size as they are (not standardized).
    init(_ rect: CGRect) {
        self.init(x: Double(rect.origin.x), y: Double(rect.origin.y),
                  width: Double(rect.size.width), height: Double(rect.size.height))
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
