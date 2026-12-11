import Foundation

/// One AppleScript row = one Finder tab (spec 5.8).
public struct FinderRow: Equatable {
    public let index: Int          // AppleScript Finder window index (1-based)
    public let id: Int?            // `id of Finder window i`
    public let bounds: AXRect?     // from {left, top, right, bottom}
    public let name: String        // display name
    public let path: String?       // POSIX path, nil when unreadable

    public init(index: Int, id: Int?, bounds: AXRect?, name: String, path: String?) {
        self.index = index
        self.id = id
        self.bounds = bounds
        self.name = name
        self.path = path
    }
}

/// One on-screen Finder window from the system window list, front to back.
public struct ScreenWindow: Equatable {
    public let number: Int
    public let frame: AXRect

    public init(number: Int, frame: AXRect) {
        self.number = number
        self.frame = frame
    }
}

/// The tab bar of one AX Finder window.
public struct TabBar: Equatable {
    public let frame: AXRect
    public let title: String?      // window AXTitle
    public let tabs: [String]      // tab titles in tab-bar order (empty = no tab bar)
    public let selected: Int?      // index into tabs

    public init(frame: AXRect, title: String?, tabs: [String], selected: Int?) {
        self.frame = frame
        self.title = title
        self.tabs = tabs
        self.selected = selected
    }
}

/// One tab as the glue read it from AX.
public struct TabButton: Equatable {
    public let title: String
    public let x: Double
    public let selected: Bool?

    public init(title: String, x: Double, selected: Bool?) {
        self.title = title
        self.x = x
        self.selected = selected
    }
}

public struct FinderOrderResult: Equatable {
    public let paths: [String]     // final order, only paths ending in "/", deduped (first kept)
    public let notes: [String]     // human-readable decisions for --debug
}

/// Spec 5.8: visible tab of every on-screen Finder window (front to back), then each window's
/// background tabs (tab-bar order from right of the selected tab, wrapping), then everything else.
public enum FinderOrder {
    public static let fieldSeparator: Character = "\u{1F}"
    public static let rowSeparator: Character = "\u{1E}"

    /// Parses the AppleScript output (fields: index, id, "l,t,r,b", name, path; rows end with
    /// the row separator). Rows without exactly 5 fields or with a non-integer index are skipped.
    public static func parseRows(_ output: String) -> [FinderRow] {
        var rows: [FinderRow] = []
        for raw in output.split(separator: rowSeparator) {
            let fields = raw.split(separator: fieldSeparator, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 5, let index = Int(trimmed(fields[0])) else { continue }
            let id = Int(trimmed(fields[1]))
            rows.append(FinderRow(index: index, id: id == 0 ? nil : id, bounds: parseBounds(fields[2]),
                                  name: fields[3], path: fields[4].isEmpty ? nil : fields[4]))
        }
        return rows
    }

    /// Sorts tab buttons by x (stable) and resolves the selected tab: the unique one flagged
    /// selected; otherwise the unique one whose title equals the window title; otherwise nil.
    public static func makeTabBar(frame: AXRect, title: String?, buttons: [TabButton]) -> TabBar {
        let sorted = buttons.enumerated()
            .sorted { $0.element.x != $1.element.x ? $0.element.x < $1.element.x : $0.offset < $1.offset }
            .map { $0.element }
        let flagged = sorted.indices.filter { sorted[$0].selected == true }
        var selected: Int? = flagged.count == 1 ? flagged[0] : nil
        if selected == nil, let title = title {
            let want = normalize(title)
            let byTitle = sorted.indices.filter { normalize(sorted[$0].title) == want }
            if byTitle.count == 1 { selected = byTitle[0] }
        }
        return TabBar(frame: frame, title: title, tabs: sorted.map { $0.title }, selected: selected)
    }

    public static func order(rows: [FinderRow], screen: [ScreenWindow], tabBars: [TabBar]) -> FinderOrderResult {
        guard !screen.isEmpty else {
            let paths = folderPaths(rows)
            return FinderOrderResult(paths: paths, notes: [
                "no on-screen Finder window: AppleScript order",
                "order: 0 visible, 0 background, \(rows.count) other -> \(paths.count) paths",
            ])
        }
        // Positions in `rows`; `rows` is in AppleScript order.
        var used = Set<Int>()
        var barsTaken = Set<Int>()
        var visible: [Int] = []
        var background: [Int] = []
        var notes: [String] = []

        for v in screen {
            let barIndex = pickBar(for: v, rows: rows, tabBars: tabBars, taken: barsTaken)
            if let b = barIndex { barsTaken.insert(b) }
            let bar = barIndex.map { tabBars[$0] }

            var r0 = rows.indices.first(where: { !used.contains($0) && rows[$0].id == v.number })
            var how = r0 == nil ? "none" : "id"
            if r0 == nil, let want = bar.flatMap(visibleTitle).map(normalize) {
                let hits = rows.indices.filter {
                    !used.contains($0) && groupMatch(rows[$0].bounds, v.frame) && normalize(rows[$0].name) == want
                }
                if hits.count == 1 {
                    r0 = hits[0]
                    how = "title"
                }
            }

            let group = rows.indices.filter { $0 != r0 && !used.contains($0) && groupMatch(rows[$0].bounds, v.frame) }
            if let r = r0 {
                used.insert(r)
                visible.append(r)
            }
            used.formUnion(group)

            var remaining = group
            if let bar = bar, let sel = bar.selected, bar.tabs.indices.contains(sel) {
                for k in 1..<bar.tabs.count {
                    let title = normalize(bar.tabs[(sel + k) % bar.tabs.count])
                    if let pos = remaining.firstIndex(where: { normalize(rows[$0].name) == title }) {
                        background.append(remaining.remove(at: pos))
                    }
                }
            }
            background += remaining

            let visibleNote = r0.map { " (#\(rows[$0].index) \"\(rows[$0].name)\")" } ?? ""
            notes.append("window \(v.number): visible by \(how)\(visibleNote), tab bar \(describe(bar)), "
                         + "group \(group.count), unmatched background \(remaining.count)")
        }

        let others = rows.indices.filter { !used.contains($0) }
        let paths = folderPaths((visible + background + others).map { rows[$0] })
        notes.append("order: \(visible.count) visible, \(background.count) background, \(others.count) other"
                     + " -> \(paths.count) paths")
        return FinderOrderResult(paths: paths, notes: notes)
    }

    /// Unicode canonical composition + U+00A0 → space; used for every title/name comparison.
    public static func normalize(_ s: String) -> String {
        s.precomposedStringWithCanonicalMapping.replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    // MARK: - Helpers

    private static func trimmed(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "l,t,r,b" → rect; nil unless four numbers.
    private static func parseBounds(_ s: String) -> AXRect? {
        let parts = s.split(separator: ",", omittingEmptySubsequences: false).map { Double(trimmed(String($0))) }
        guard parts.count == 4, let l = parts[0], let t = parts[1], let r = parts[2], let b = parts[3] else {
            return nil
        }
        return AXRect(x: l, y: t, width: r - l, height: b - t)
    }

    private static func near(_ a: AXRect, _ b: AXRect, _ tolerance: Double) -> Bool {
        abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance
            && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }

    private static func groupMatch(_ bounds: AXRect?, _ frame: AXRect) -> Bool {
        guard let bounds = bounds else { return false }
        return near(bounds, frame, FinderFolderTuning.groupBoundsTolerance)
    }

    /// The not-yet-taken tab bar whose frame matches the window; among several, the one titled
    /// like the row whose id is the window number; else the first.
    private static func pickBar(for v: ScreenWindow, rows: [FinderRow], tabBars: [TabBar], taken: Set<Int>) -> Int? {
        let candidates = tabBars.indices.filter {
            !taken.contains($0) && near(tabBars[$0].frame, v.frame, FinderFolderTuning.frameMatchTolerance)
        }
        if candidates.count > 1, let name = rows.first(where: { $0.id == v.number })?.name {
            let want = normalize(name)
            if let hit = candidates.first(where: { tabBars[$0].title.map(normalize) == want }) { return hit }
        }
        return candidates.first
    }

    /// Title of the visible tab: the selected tab's, else the window title.
    private static func visibleTitle(_ bar: TabBar) -> String? {
        if let sel = bar.selected, bar.tabs.indices.contains(sel) { return bar.tabs[sel] }
        return bar.title
    }

    private static func describe(_ bar: TabBar?) -> String {
        guard let bar = bar else { return "none" }
        var sel = "none"
        if let s = bar.selected, bar.tabs.indices.contains(s) { sel = "\"\(bar.tabs[s])\"" }
        return "\(bar.tabs.count) tabs, selected \(sel)"
    }

    private static func folderPaths(_ rows: [FinderRow]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for r in rows {
            guard let p = r.path, p.hasSuffix("/") else { continue }
            if seen.insert(p).inserted { result.append(p) }
        }
        return result
    }
}
