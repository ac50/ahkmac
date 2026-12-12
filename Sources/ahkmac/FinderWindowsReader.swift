import AhkMacCore
import AppKit
import ApplicationServices
import Foundation

/// Spec 5.8: the two sources that order Finder's tabs besides AppleScript — the system's
/// window list (on-screen, or all windows) and Finder's tab bars, read through Accessibility.
/// The merge is `FinderOrder.order` (Core). Call from the action queue or the Finder snapshot
/// queue, never from the main thread. It logs only through `Debug.log`; the results, the tab-bar
/// read's note included, go back to the caller.
enum FinderWindowsReader {
    /// Finder's process, nil when it is not running.
    static func finderPID() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: FinderFolder.finderBundleID)
            .first { !$0.isTerminated }?.processIdentifier
    }

    /// Finder's on-screen windows at layer 0, front to back (the window list's order). One window
    /// list call. Window numbers and bounds need no permission.
    static func onScreenWindows(pid: pid_t) -> [ScreenWindow] {
        windows(pid: pid, options: [.optionOnScreenOnly, .excludeDesktopElements], what: "on-screen")
    }

    /// Like `onScreenWindows`, but every Finder window, including those on other Spaces (spec 5.8),
    /// in the window list's order. One window list call.
    static func allWindows(pid: pid_t) -> [ScreenWindow] {
        windows(pid: pid, options: [.optionAll, .excludeDesktopElements], what: "all")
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
            return ScreenWindow(number: number, frame: AXRect(rect))
        }
    }

    /// The tab bar of each standard Finder window. Every AX call is capped by the global
    /// timeout (spec 5.0) and the whole read by `tabReadBudget`. A window that fails, or is
    /// not finished when the budget runs out or an AX call times out, is left out; `note`
    /// says which and why. The note is for `--debug` only, and "" when it is off. Never throws.
    static func tabBars(pid: pid_t) -> (bars: [TabBar], note: String) {
        TabBarRead(pid: pid).run()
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
    private let start = Clock.now()
    private var calls = 0
    /// For the note; only filled under `--debug` (`addToNote`).
    private var skipped: [String] = []

    init(pid: pid_t) {
        reader = AXElementReader(pid: pid)
    }

    func run() -> (bars: [TabBar], note: String) {
        var bars: [TabBar] = []
        let windows: [AXUIElement]
        do {
            windows = try ask("AXWindows") {
                AXElementReader.copy(reader.app, kAXWindowsAttribute).flatMap(AXElementReader.elements)
            } ?? []
        } catch {
            windows = []
            addToNote("stopped: \(Self.stop(error).reason)")
        }
        for (index, window) in windows.enumerated() {
            do {
                if let found = try bar(of: window, number: index + 1) { bars.append(found) }
            } catch {
                let stop = Self.stop(error)
                if stop.endsRead {
                    // Bars already read are kept; this window and the rest are left out.
                    addToNote("stopped at window \(index + 1) of \(windows.count): \(stop.reason)")
                    break
                }
                addToNote("window \(index + 1) skipped: \(stop.reason)")
            }
        }
        guard Debug.enabled else { return (bars, "") }
        let ms = Clock.elapsedMs(since: start)
        let head = "tab bars: \(bars.count) bar(s) from \(windows.count) AX window(s), \(calls) AX call(s), \(ms) ms"
        return (bars, ([head] + skipped).joined(separator: "; "))
    }

    /// Adds a part to the note, under `--debug` only.
    private func addToNote(_ part: @autoclosure () -> String) {
        if Debug.enabled { skipped.append(part()) }
    }

    /// The window's tab bar; nil for a window that is not a standard window (the Desktop).
    private func bar(of window: AXUIElement, number: Int) throws -> TabBar? {
        guard let info = try ask("window attributes", { reader.info(window) }) else {
            throw TabReadStop(reason: "window attributes missing", endsRead: false)
        }
        guard info.role == FinderAXNames.window, info.subrole == FinderAXNames.standardWindow else {
            addToNote("window \(number): \(info.role ?? "-")/\(info.subrole ?? "-"), not a standard window")
            return nil
        }
        guard let frame = info.frame else { throw TabReadStop(reason: "no position or size", endsRead: false) }
        let children = try ask("window children") { reader.children(window) } ?? []
        var group: AXUIElement?
        for child in children {
            let role = try ask("child role") { AXElementReader.copy(child, kAXRoleAttribute) }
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
        var tabs = try ask("AXTabs") {
            AXElementReader.copy(group, FinderAXNames.tabs).flatMap(AXElementReader.elements)
        } ?? []
        let fromChildren = tabs.isEmpty
        if fromChildren { tabs = try ask("tab group children") { reader.children(group) } ?? [] }
        var read: [(title: String, x: Double?, selected: Bool?)] = []
        for tab in tabs {
            guard let values = try ask("tab attributes", { AXElementReader.batch(tab, Self.tabAttributes) })
            else { continue }
            if fromChildren, values[0] as? String != FinderAXNames.radioButton
                || values[1] as? String != FinderAXNames.tabButton { continue }
            let x = values[4].flatMap(AXElementReader.point).map { Double($0.x) }
            // AXValue is 1 or true for the selected tab: CFBoolean and CFNumber both read as NSNumber.
            read.append((title: values[2] as? String ?? "", x: x, selected: (values[3] as? NSNumber)?.boolValue))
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
        guard Clock.now() - start < budget else {
            throw TabReadStop(reason: "\(Int(budget * 1000)) ms budget used before \(what)", endsRead: true)
        }
        calls += 1
        do {
            return try call().get()
        } catch let error as AXReadError {
            throw TabReadStop(reason: "\(what): \(error.kind)", endsRead: error.kind == .timeout)
        }
    }

    private static func stop(_ error: Error) -> TabReadStop {
        error as? TabReadStop ?? TabReadStop(reason: "\(error)", endsRead: true)
    }
}
