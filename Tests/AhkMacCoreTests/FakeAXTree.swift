@testable import AhkMacCore

/// In-memory AX tree for Core tests (`Node = Int`). Every reader call except `isSame`
/// counts in `calls` and advances `clock` by `callCost`.
final class FakeAXTree: AXTreeReader {
    typealias Node = Int

    var infos: [Int: AXNodeInfo] = [:]
    var childrenOf: [Int: [Int]] = [:]
    var parentOf: [Int: Int] = [:]
    var focused: AXFetch<Int> = .missing
    var main: AXFetch<Int> = .missing
    var focusedEl: AXFetch<Int> = .missing
    var values: [Int: String] = [:]
    var focusedFlags: [Int: Bool] = [:]
    var selected: [Int: [Int]] = [:]
    /// Owning process per node; a node not listed belongs to pid 1.
    var pids: [Int: Int32] = [:]
    /// Only the pid read of these nodes fails.
    var failingPids: [Int: AXErrorKind] = [:]
    /// Every read on these nodes fails with the given kind (`.missing` reads as missing).
    var failing: [Int: AXErrorKind] = [:]
    var callCost: Double = 0

    private(set) var clock: Double = 0
    private(set) var calls = 0

    func now() -> Double { clock }

    /// Registers `id`'s info; with `parent`, appends `id` to the parent's children and
    /// records the parent link.
    @discardableResult
    func add(_ id: Int, role: String? = nil, subrole: String? = nil, identifier: String? = nil,
             title: String? = nil, frame: AXRect? = nil, parent: Int? = nil) -> Int {
        infos[id] = AXNodeInfo(role: role, subrole: subrole, identifier: identifier, title: title, frame: frame)
        if let parent {
            childrenOf[parent, default: []].append(id)
            parentOf[id] = parent
        }
        return id
    }

    func focusedWindow() -> AXFetch<Int> { tick(); return focused }
    func mainWindow() -> AXFetch<Int> { tick(); return main }
    func focusedElement() -> AXFetch<Int> { tick(); return focusedEl }
    func info(_ node: Int) -> AXFetch<AXNodeInfo> { lookup(node, infos[node]) }
    func parent(_ node: Int) -> AXFetch<Int> { lookup(node, parentOf[node]) }
    func children(_ node: Int) -> AXFetch<[Int]> { lookup(node, childrenOf[node] ?? []) }
    func selectedRows(_ node: Int) -> AXFetch<[Int]> { lookup(node, selected[node]) }
    func value(_ node: Int) -> AXFetch<String> { lookup(node, values[node]) }
    func isFocused(_ node: Int) -> AXFetch<Bool> { lookup(node, focusedFlags[node]) }
    func pid(_ node: Int) -> AXFetch<Int32> {
        if let kind = failingPids[node] {
            tick()
            return .failed(kind)
        }
        return lookup(node, pids[node] ?? 1)
    }
    func isSame(_ a: Int, _ b: Int) -> Bool { a == b }

    private func tick() {
        calls += 1
        clock += callCost
    }

    private func lookup<T>(_ node: Int, _ stored: T?) -> AXFetch<T> {
        tick()
        if let kind = failing[node] { return kind == .missing ? .missing : .failed(kind) }
        guard let stored else { return .missing }
        return .value(stored)
    }
}
