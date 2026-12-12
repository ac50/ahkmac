import AhkMacCore
import AppKit
import ApplicationServices
import Foundation

/// Spec 5.8: the two sources that order Finder's tabs besides AppleScript — the system's
/// window list (on-screen, or all windows) and Finder's tab bars, read through Accessibility.
/// The merge is `FinderOrder.order` (Core). Call from the action queue or the Finder snapshot
/// queue, never from the main thread. Results go to `Debug.log` only.
enum FinderWindowsReader {
    /// Finder's bundle id (`FinderFolder.finderBundleID`).
    static var finderBundleID: String { FinderFolder.finderBundleID }

    /// Finder's process, nil when it is not running.
    static func finderPID() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: finderBundleID)
            .first { !$0.isTerminated }?.processIdentifier
    }

    /// Finder's windows at layer 0, each list in the order the window list gives it: `onScreen`
    /// (front to back) and `all`, which also has windows on other Spaces (spec 5.8). One window
    /// list call each. Window numbers and bounds need no permission.
    static func screenWindows(pid: pid_t) -> (onScreen: [ScreenWindow], all: [ScreenWindow]) {
        (onScreen: onScreenWindows(pid: pid),
         all: windows(pid: pid, options: [.optionAll, .excludeDesktopElements], what: "all"))
    }

    /// Only the on-screen list (front to back): one window list call.
    static func onScreenWindows(pid: pid_t) -> [ScreenWindow] {
        windows(pid: pid, options: [.optionOnScreenOnly, .excludeDesktopElements], what: "on-screen")
    }

    /// One window list call, filtered to `pid` at layer 0; the list's order is kept.
    private static func windows(pid: pid_t, options: CGWindowListOption, what: String) -> [ScreenWindow] {
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            Debug.log("finder windows: no \(what) window list")
            return []
        }
        return list.compactMap { entry in
            guard (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (entry[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let number = (entry[kCGWindowNumber as String] as? NSNumber)?.intValue,
                  let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
            return ScreenWindow(number: number, frame: AXRect(x: Double(rect.origin.x), y: Double(rect.origin.y),
                                                              width: Double(rect.size.width),
                                                              height: Double(rect.size.height)))
        }
    }

    /// The tab bar of each standard Finder window. Every AX call is capped by the global
    /// timeout (spec 5.0) and the whole read by `tabReadBudget`. A window that fails, or is
    /// not finished when the budget runs out or an AX call times out, is left out; `note`
    /// says which and why. Never throws.
    static func tabBars(pid: pid_t) -> (bars: [TabBar], note: String) {
        TabBarRead(pid: pid).run()
    }

    // MARK: - AX helpers

    /// One attribute; errors classified with `AXErrorCodes.classify` (spec 5.0).
    fileprivate static func copy(_ element: AXUIElement, _ attribute: String) -> AXFetch<AnyObject> {
        var raw: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &raw)
        guard err == .success else { return fetchError(Int32(err.rawValue)) }
        guard let raw else { return .missing }
        return .value(raw)
    }

    /// One batched read (options 0, spec 5.0): an absent attribute is nil, any other
    /// per-entry error fails the read.
    fileprivate static func batch(_ element: AXUIElement, _ attributes: [String]) -> AXFetch<[AnyObject?]> {
        var values: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray,
                                                         AXCopyMultipleAttributeOptions(rawValue: 0), &values)
        guard err == .success else { return fetchError(Int32(err.rawValue)) }
        let raw: AnyObject? = values
        let items = raw as? [AnyObject] ?? []
        var result: [AnyObject?] = []
        for index in attributes.indices {
            let entry: AnyObject? = index < items.count ? items[index] : nil
            guard let object = entry, let code = errorCode(object) else {
                result.append(entry)
                continue
            }
            if let kind = AXErrorCodes.classify(code), kind != .missing { return .failed(kind) }
            result.append(nil)
        }
        return .value(result)
    }

    /// The AXUIElements of an array value; nil when the value is not an array.
    fileprivate static func elements(_ object: AnyObject) -> [AXUIElement]? {
        guard let items = object as? [AnyObject] else { return nil }
        return items.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }

    /// x of an AXValue holding a CGPoint.
    fileprivate static func pointX(_ object: AnyObject?) -> Double? {
        var point = CGPoint.zero
        guard let object, CFGetTypeID(object) == AXValueGetTypeID() else { return nil }
        let value = object as! AXValue
        guard AXValueGetType(value) == .cgPoint, AXValueGetValue(value, .cgPoint, &point) else { return nil }
        return Double(point.x)
    }

    /// `.missing` for absent attributes, `.failed` otherwise.
    private static func fetchError<T>(_ code: Int32) -> AXFetch<T> {
        guard let kind = AXErrorCodes.classify(code), kind != .missing else { return .missing }
        return .failed(kind)
    }

    /// The code of a batched entry that is an AXError value.
    private static func errorCode(_ object: AnyObject) -> Int32? {
        guard CFGetTypeID(object) == AXValueGetTypeID() else { return nil }
        let value = object as! AXValue
        guard AXValueGetType(value) == .axError else { return nil }
        var code: Int32 = AXErrorCodes.failure
        _ = AXValueGetValue(value, .axError, &code)
        return code
    }
}

/// Role, subrole and attribute names of Finder's windows and tab bars (spec 5.8).
private enum FinderAXNames {
    static let window = "AXWindow", standardWindow = "AXStandardWindow", tabGroup = "AXTabGroup",
        tabs = "AXTabs", radioButton = "AXRadioButton", tabButton = "AXTabButton"
}

/// Why a window, or the whole read, was given up.
private struct TabReadStop: Error {
    let reason: String
    /// The budget is used or an AX call timed out: no further window is read.
    let endsRead: Bool
}

/// One `tabBars` call: the budget, the AX call count and the windows left out.
private final class TabBarRead {
    private static let tabAttributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute,
                                        kAXValueAttribute, kAXPositionAttribute]

    private let reader: AXElementReader
    private let start = ProcessInfo.processInfo.systemUptime
    private var calls = 0
    private var skipped: [String] = []

    init(pid: pid_t) {
        reader = AXElementReader(pid: pid)
    }

    func run() -> (bars: [TabBar], note: String) {
        var bars: [TabBar] = []
        let windows: [AXUIElement]
        do {
            windows = try ask("AXWindows") { FinderWindowsReader.copy(reader.app, kAXWindowsAttribute) }
                .flatMap(FinderWindowsReader.elements) ?? []
        } catch {
            windows = []
            skipped.append("stopped: \(Self.stop(error).reason)")
        }
        for (index, window) in windows.enumerated() {
            do {
                if let found = try bar(of: window, number: index + 1) { bars.append(found) }
            } catch {
                let stop = Self.stop(error)
                if stop.endsRead {
                    // Bars already read are kept; this window and the rest are left out.
                    skipped.append("stopped at window \(index + 1) of \(windows.count): \(stop.reason)")
                    break
                }
                skipped.append("window \(index + 1) skipped: \(stop.reason)")
            }
        }
        let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        let head = "tab bars: \(bars.count) bar(s) from \(windows.count) AX window(s), \(calls) AX call(s), \(ms) ms"
        return (bars, ([head] + skipped).joined(separator: "; "))
    }

    /// The window's tab bar; nil for a window that is not a standard window (the Desktop).
    private func bar(of window: AXUIElement, number: Int) throws -> TabBar? {
        guard let info = try ask("window attributes", { reader.info(window) }) else {
            throw TabReadStop(reason: "window attributes missing", endsRead: false)
        }
        guard info.role == FinderAXNames.window, info.subrole == FinderAXNames.standardWindow else {
            skipped.append("window \(number): \(info.role ?? "-")/\(info.subrole ?? "-"), not a standard window")
            return nil
        }
        guard let frame = info.frame else { throw TabReadStop(reason: "no position or size", endsRead: false) }
        let children = try ask("window children") { reader.children(window) } ?? []
        var group: AXUIElement?
        for child in children {
            let role = try ask("child role") { FinderWindowsReader.copy(child, kAXRoleAttribute) }
            if role as? String == FinderAXNames.tabGroup {
                group = child
                break
            }
        }
        // No tab bar: the window has one tab (spec 5.8).
        guard let group else { return TabBar(frame: frame, title: info.title, tabs: [], selected: nil) }
        let tabs = try buttons(of: group)
        return FinderOrder.makeTabBar(frame: frame, title: info.title, buttons: tabs)
    }

    /// The group's `AXTabs`; when missing or empty, its children that are tab buttons (this
    /// skips the "+" button). x is the tab's position; when any tab has none, every tab's
    /// index in the list is used instead, so the list order is kept.
    private func buttons(of group: AXUIElement) throws -> [TabButton] {
        var tabs = try ask("AXTabs") { FinderWindowsReader.copy(group, FinderAXNames.tabs) }
            .flatMap(FinderWindowsReader.elements) ?? []
        let fromChildren = tabs.isEmpty
        if fromChildren { tabs = try ask("tab group children") { reader.children(group) } ?? [] }
        var read: [(title: String, x: Double?, selected: Bool?)] = []
        for tab in tabs {
            guard let values = try ask("tab attributes", { FinderWindowsReader.batch(tab, Self.tabAttributes) })
            else { continue }
            if fromChildren, values[0] as? String != FinderAXNames.radioButton
                || values[1] as? String != FinderAXNames.tabButton { continue }
            // AXValue is 1 or true for the selected tab: CFBoolean and CFNumber both read as NSNumber.
            read.append((title: values[2] as? String ?? "", x: FinderWindowsReader.pointX(values[4]),
                         selected: (values[3] as? NSNumber)?.boolValue))
        }
        let byPosition = read.allSatisfy { $0.x != nil }
        return read.enumerated().map { index, tab in
            TabButton(title: tab.title, x: byPosition ? (tab.x ?? 0) : Double(index), selected: tab.selected)
        }
    }

    /// One AX call within the budget: the value, nil when the attribute is absent. Throws
    /// on any other error, and instead of calling once the budget is used.
    private func ask<T>(_ what: String, _ call: () -> AXFetch<T>) throws -> T? {
        let budget = FinderFolderTuning.tabReadBudget
        guard ProcessInfo.processInfo.systemUptime - start < budget else {
            throw TabReadStop(reason: "\(Int(budget * 1000)) ms budget used before \(what)", endsRead: true)
        }
        calls += 1
        switch call() {
        case .value(let value): return value
        case .missing: return nil
        case .failed(let kind): throw TabReadStop(reason: "\(what): \(kind)", endsRead: kind == .timeout)
        }
    }

    private static func stop(_ error: Error) -> TabReadStop {
        error as? TabReadStop ?? TabReadStop(reason: "\(error)", endsRead: true)
    }
}
