import AhkMacCore
import ApplicationServices
import Foundation

/// `--debug` trace (spec 7.1). With `enabled` false every entry point returns at once
/// and makes no AX call.
enum Debug {
    /// Set once in main.swift before the event tap starts; read-only afterwards.
    static var enabled = false

    private static let queue = DispatchQueue(label: "ahkmac.debug")
    private static let busyLock = NSLock()
    private static var busy = false

    static func log(_ message: @autoclosure () -> String) {
        guard enabled else { return }
        emit(message())
    }

    /// Dumps the subtree under `root` on the debug queue, within the 7.1 depth, node and
    /// time limits; stops at the first AX timeout. Only nodes under `valuesUnder` also
    /// get AXValue, AXFocused and the AXSelectedRows count. A request that arrives while
    /// the previous dump is still running is dropped.
    static func dump(pid: pid_t, root: AXUIElement, label: String, valuesUnder: AXUIElement?) {
        guard enabled else { return }
        guard setBusy(true) == false else {
            emit("dump \(label): dropped, previous dump still running")
            return
        }
        queue.async {
            var walk = DumpWalk(reader: AXElementReader(pid: pid), label: label, valuesUnder: valuesUnder)
            walk.run(root)
            _ = Debug.setBusy(false)
        }
    }

    /// Role, subrole, identifier and the clipped title of one node, as the dumps show it.
    static func summary(_ info: AXNodeInfo) -> String {
        var parts = [info.role ?? "-"]
        if let subrole = info.subrole { parts.append("subrole=\(subrole)") }
        if let identifier = info.identifier { parts.append("id=\(identifier)") }
        if let title = info.title { parts.append("title=\(clip(title, FinderFolderTuning.dumpTitleChars))") }
        return parts.joined(separator: " ")
    }

    /// Sets the flag and returns its previous value.
    private static func setBusy(_ value: Bool) -> Bool {
        busyLock.lock()
        defer { busyLock.unlock() }
        let previous = busy
        busy = value
        return previous
    }
}

extension AXFetch {
    /// For `--debug`: `show(value)`, by default the value itself; otherwise `label` followed by
    /// "missing" or "unreadable (kind)".
    func debugText(_ label: String = "", _ show: (T) -> String = { "\($0)" }) -> String {
        switch self {
        case .value(let value): return show(value)
        case .missing: return label + "missing"
        case .failed(let kind): return label + "unreadable (\(kind))"
        }
    }
}

/// Outside `Debug`, whose own `log` would shadow the global one.
private func emit(_ message: String) {
    log("debug: \(message)")
}

private struct DumpWalk {
    let reader: AXElementReader
    let label: String
    let valuesUnder: AXUIElement?
    let start = ProcessInfo.processInfo.systemUptime
    var nodes = 0
    /// Why the walk ended early, if it did.
    var stop: String?

    init(reader: AXElementReader, label: String, valuesUnder: AXUIElement?) {
        self.reader = reader
        self.label = label
        self.valuesUnder = valuesUnder
    }

    mutating func run(_ root: AXUIElement) {
        emit("dump \(label) (pid \(reader.pid as pid_t)) begin")
        visit(root, depth: 0, inValues: false)
        let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        emit("dump \(label) end: \(nodes) nodes, \(ms) ms" + (stop.map { ", truncated: \($0)" } ?? ""))
    }

    private mutating func visit(_ node: AXUIElement, depth: Int, inValues: Bool) {
        guard stop == nil else { return }
        if nodes >= FinderFolderTuning.dumpNodes { stop = "node limit"; return }
        if ProcessInfo.processInfo.systemUptime - start > FinderFolderTuning.dumpBudget { stop = "time budget"; return }
        nodes += 1
        let withValues = inValues || (valuesUnder.map { reader.isSame($0, node) } ?? false)
        var line = describe(reader.info(node), "info", Debug.summary)
        if withValues && stop == nil {
            line += " " + describe(reader.value(node), "value") { "value=\(clip($0, FinderFolderTuning.dumpValueChars))" }
        }
        if withValues && stop == nil {
            line += " " + describe(reader.isFocused(node), "focused") { "focused=\($0)" }
        }
        if withValues && stop == nil {
            line += " " + describe(reader.selectedRows(node), "selectedRows") { "selectedRows=\($0.count)" }
        }
        emit("dump \(label): " + String(repeating: "  ", count: depth) + line)
        guard stop == nil, depth < FinderFolderTuning.dumpDepth else { return }
        switch reader.children(node) {
        case .value(let kids):
            for kid in kids where stop == nil { visit(kid, depth: depth + 1, inValues: withValues) }
        case .missing:
            break
        case .failed(let kind):
            if kind == .timeout { stop = "AX timeout" }
            emit("dump \(label): " + String(repeating: "  ", count: depth + 1) + "children: \(kind)")
        }
    }

    /// Formats one read; an AX timeout ends the walk.
    private mutating func describe<T>(_ fetch: AXFetch<T>, _ name: String, _ show: (T) -> String) -> String {
        if case .failed(.timeout) = fetch { stop = "AX timeout" }
        return fetch.debugText("\(name)=", show)
    }
}

/// Truncated to `max` characters, one line, quoted.
private func clip(_ text: String, _ max: Int) -> String {
    let cut = text.count > max ? String(text.prefix(max)) + "…" : text
    let flat = cut.replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\r", with: "\\r")
    return "\"\(flat)\""
}
