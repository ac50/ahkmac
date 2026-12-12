import XCTest
@testable import AhkMacCore

final class FinderOrderTests: XCTestCase {
    private let F = AXRect(x: 100, y: 100, width: 800, height: 600)
    private let F2 = AXRect(x: 300, y: 250, width: 700, height: 500)
    private let M = AXRect(x: 0, y: 1000, width: 500, height: 400)      // matches no window used for ordering
    private let fs = String(FinderOrder.fieldSeparator), rs = String(FinderOrder.rowSeparator)

    private func row(_ index: Int, _ id: Int?, _ bounds: AXRect?, _ name: String, _ path: String?) -> FinderRow {
        FinderRow(index: index, id: id, bounds: bounds, name: name, path: path)
    }
    /// A tab bar whose window title is the selected tab's title.
    private func bar(_ frame: AXRect, _ tabs: [String], selected: Int?) -> TabBar {
        TabBar(frame: frame, title: selected.map { tabs[$0] }, tabs: tabs, selected: selected)
    }

    // Spec 5.8 calibration case: one window, rows in tab creation order, home tab visible.
    private var userRows: [FinderRow] {
        [row(1, 11, F, "xx1", "/p/xx1/"), row(2, 10, F, "xx0", "/p/xx0/"), row(3, 12, F, "xx2", "/p/xx2/"),
         row(4, 13, F, "a", "/p/a/"), row(5, 14, F, "xx", "/Users/xx/"), row(6, 15, F, "b", "/p/b/")]
    }
    private let userRowIDs: Set<Int> = [10, 11, 12, 13, 14, 15]
    /// One window per tab of `userRows`, as the all-windows list gives them across Spaces.
    private var allUserWindows: [ScreenWindow] { (10...15).map { w($0) } }
    /// Window `number` at F.
    private func w(_ number: Int) -> ScreenWindow { ScreenWindow(number: number, frame: F) }
    // W1 (front, F): p1 visible, p2. W2 (F2): q1, q2 visible. AppleScript order mixes them.
    private var twoWindowRows: [FinderRow] {
        [row(1, 201, F2, "q1", "/q1/"), row(2, 102, F, "p2", "/p2/"),
         row(3, 202, F2, "q2", "/q2/"), row(4, 101, F, "p1", "/p1/")]
    }
    private var twoWindowScreen: [ScreenWindow] {
        [ScreenWindow(number: 101, frame: F), ScreenWindow(number: 202, frame: F2)]
    }

    func testParseRows() {
        let out = "1\(fs)42\(fs)10,20,110,220\(fs)two\nlines\(fs)/a/b\nc/\(rs)"
            + "2\(fs)\(fs)\(fs)Recents\(fs)\(rs)"
            + "3\(fs)7\(fs)x\(rs)"                                     // malformed: 3 fields
            + "\(rs)"                                                   // empty row
            + "\n"
        XCTAssertEqual(FinderOrder.parseRows(out), [
            row(1, 42, AXRect(x: 10, y: 20, width: 100, height: 200), "two\nlines", "/a/b\nc/"),
            row(2, nil, nil, "Recents", nil),
        ])
        XCTAssertEqual(FinderOrder.parseRows("4\(fs)0\(fs)-5,0,5,10\(fs)n\(fs)/n/\(rs)x\(fs)1\(fs)\(fs)y\(fs)/y/\(rs)"),
                       [row(4, nil, AXRect(x: -5, y: 0, width: 10, height: 10), "n", "/n/")])  // id 0 → nil; bad index skipped
        XCTAssertEqual(FinderOrder.parseRows(""), [])
    }

    func testMakeTabBarSortsByXAndPicksValue() {
        let b = FinderOrder.makeTabBar(frame: F, title: nil, buttons: [
            TabButton(title: "c", x: 300, selected: false),
            TabButton(title: "a", x: 100, selected: nil),
            TabButton(title: "b", x: 200, selected: true),
        ])
        XCTAssertEqual(b, TabBar(frame: F, title: nil, tabs: ["a", "b", "c"], selected: 1))
        XCTAssertEqual(FinderOrder.makeTabBar(frame: F, title: "x", buttons: []),
                       TabBar(frame: F, title: "x", tabs: [], selected: nil))
    }

    func testMakeTabBarFallsBackToWindowTitle() {
        let one = FinderOrder.makeTabBar(frame: F, title: "iCloud\u{00A0}Drive", buttons: [
            TabButton(title: "iCloud Drive", x: 20, selected: false),
            TabButton(title: "Docs", x: 10, selected: nil),
        ])
        XCTAssertEqual(one.tabs, ["Docs", "iCloud Drive"])
        XCTAssertEqual(one.selected, 1)
        let several = FinderOrder.makeTabBar(frame: F, title: "b", buttons: [
            TabButton(title: "a", x: 10, selected: true), TabButton(title: "b", x: 20, selected: true),
        ])
        XCTAssertEqual(several.selected, 1)
        let twoSame = FinderOrder.makeTabBar(frame: F, title: "src", buttons: [
            TabButton(title: "src", x: 10, selected: nil), TabButton(title: "src", x: 20, selected: nil),
        ])
        XCTAssertNil(twoSame.selected)
    }

    func testUserScenarioVisibleTabFirstThenBarOrder() {
        let r = FinderOrder.order(rows: userRows, windows: [ScreenWindow(number: 14, frame: F)],
                                  tabBars: [bar(F, ["xx0", "xx1", "xx2", "a", "xx", "b"], selected: 4)])
        XCTAssertEqual(r.paths, ["/Users/xx/", "/p/b/", "/p/xx0/", "/p/xx1/", "/p/xx2/", "/p/a/"])
        XCTAssertFalse(r.notes.isEmpty)
    }

    func testTwoWindowsCurrentTabsFirst() {
        let r = FinderOrder.order(rows: twoWindowRows, windows: twoWindowScreen,
                                  tabBars: [bar(F2, ["q1", "q2"], selected: 1), bar(F, ["p1", "p2"], selected: 0)])
        XCTAssertEqual(r.paths, ["/p1/", "/q2/", "/p2/", "/q1/"])
    }

    func testSharedFrameWindowsVisibleTabsFirst() {
        // Both windows at F (maximized): W1 shows p1 (bg p2), W2 shows q2 (bg q1).
        let rows = [row(1, 201, F, "q1", "/q1/"), row(2, 102, F, "p2", "/p2/"),
                    row(3, 202, F, "q2", "/q2/"), row(4, 101, F, "p1", "/p1/")]
        let screen = [ScreenWindow(number: 101, frame: F), ScreenWindow(number: 202, frame: F)]
        let r = FinderOrder.order(rows: rows, windows: screen,
                                  tabBars: [bar(F, ["q1", "q2"], selected: 1), bar(F, ["p1", "p2"], selected: 0)])
        XCTAssertEqual(r.paths, ["/p1/", "/q2/", "/p2/", "/q1/"])
        // Same, visible tabs found by title (no id matches the window numbers).
        let noIds = rows.map { row($0.index, nil, $0.bounds, $0.name, $0.path) }
        let t = FinderOrder.order(rows: noIds, windows: screen,
                                  tabBars: [bar(F, ["p1", "p2"], selected: 0), bar(F, ["q1", "q2"], selected: 1)])
        XCTAssertEqual(t.paths, ["/p1/", "/q2/", "/p2/", "/q1/"])
    }

    func testNoTabBarsBackgroundInAppleScriptOrder() {
        let r = FinderOrder.order(rows: twoWindowRows, windows: twoWindowScreen, tabBars: [])
        XCTAssertEqual(r.paths, ["/p1/", "/q2/", "/p2/", "/q1/"])
        let u = FinderOrder.order(rows: userRows, windows: [ScreenWindow(number: 14, frame: F)], tabBars: [])
        XCTAssertEqual(u.paths, ["/Users/xx/", "/p/xx1/", "/p/xx0/", "/p/xx2/", "/p/a/", "/p/b/"])
    }

    func testNoScreenFallsBackToAppleScriptOrder() {
        let rows = twoWindowRows + [row(5, 300, F, "dup", "/q1/"), row(6, nil, nil, "Recents", nil)]
        let r = FinderOrder.order(rows: rows, windows: [], tabBars: [bar(F, ["p1", "p2"], selected: 0)])
        XCTAssertEqual(r.paths, ["/q1/", "/p2/", "/q2/", "/p1/"])
    }

    func testWindowsForOrderingPrefersOnScreen() {
        let a = ScreenWindow(number: 1, frame: F), b = ScreenWindow(number: 2, frame: F2)
        let r = FinderOrder.windowsForOrdering(onScreen: [a], remembered: [], all: [b, a], rowIDs: [1, 2])
        XCTAssertEqual(r.windows, [a])
        XCTAssertEqual(r.source, .onScreen)
    }

    func testWindowsForOrderingFallsBackToAllWindows() {
        let a = ScreenWindow(number: 1, frame: F), b = ScreenWindow(number: 2, frame: F2)
        let r = FinderOrder.windowsForOrdering(onScreen: [], remembered: [], all: [b, a], rowIDs: [1, 2])
        XCTAssertEqual(r.windows, [b, a])
        XCTAssertEqual(r.source, .all)
        let none = FinderOrder.windowsForOrdering(onScreen: [], remembered: [], all: [], rowIDs: [1, 2])
        XCTAssertEqual(none.windows, [])
        XCTAssertEqual(none.source, FinderOrder.WindowSource.none)
    }

    func testWindowsForOrderingUsesRememberedWhenNothingOnScreen() {
        let r = FinderOrder.windowsForOrdering(onScreen: [], remembered: [w(14)], all: allUserWindows,
                                               rowIDs: userRowIDs)
        XCTAssertEqual(r.windows, [w(14)])
        XCTAssertEqual(r.source, .remembered)
    }

    func testRememberedDropsClosedTabs() {
        // 99 is no longer any row's id: that tab was closed since the snapshot.
        let r = FinderOrder.windowsForOrdering(onScreen: [], remembered: [w(99), w(14)], all: allUserWindows,
                                               rowIDs: userRowIDs)
        XCTAssertEqual(r.windows, [w(14)])
        XCTAssertEqual(r.source, .remembered)
        // The windows still open keep the remembered (front-to-back) order.
        let kept = FinderOrder.windowsForOrdering(onScreen: [], remembered: [w(14), w(99), w(11)],
                                                  all: allUserWindows, rowIDs: userRowIDs)
        XCTAssertEqual(kept.windows, [w(14), w(11)])
        XCTAssertEqual(kept.source, .remembered)
        let gone = FinderOrder.windowsForOrdering(onScreen: [], remembered: [w(99)], all: allUserWindows,
                                                  rowIDs: userRowIDs)
        XCTAssertEqual(gone.windows, allUserWindows)
        XCTAssertEqual(gone.source, .all)
        let nothing = FinderOrder.windowsForOrdering(onScreen: [], remembered: [w(99)], all: [], rowIDs: userRowIDs)
        XCTAssertEqual(nothing.windows, [])
        XCTAssertEqual(nothing.source, FinderOrder.WindowSource.none)
    }

    func testOnScreenWinsOverRemembered() {
        let r = FinderOrder.windowsForOrdering(onScreen: [w(12)], remembered: [w(14)], all: allUserWindows,
                                               rowIDs: userRowIDs)
        XCTAssertEqual(r.windows, [w(12)])
        XCTAssertEqual(r.source, .onScreen)
    }

    func testFinderOnAnotherSpaceVisibleTabFirst() {
        // The dialog's app is on another Space: no on-screen Finder window, nothing remembered, AX sees
        // no tab bar.
        let chosen = FinderOrder.windowsForOrdering(onScreen: [], remembered: [], all: [w(14)], rowIDs: userRowIDs)
        XCTAssertEqual(chosen.source, .all)
        let r = FinderOrder.order(rows: userRows, windows: chosen.windows, tabBars: [])
        XCTAssertEqual(r.paths.first, "/Users/xx/")
        XCTAssertEqual(r.paths, ["/Users/xx/", "/p/xx1/", "/p/xx0/", "/p/xx2/", "/p/a/", "/p/b/"])
    }

    func testRememberedStateOrdersUserScenario() {
        // Finder on another Space; the all-windows list has a window per tab, the first-created first,
        // so it cannot tell the shown tab. The snapshot taken while the user was in Finder can.
        let rememberedBar = bar(F, ["xx0", "xx1", "xx2", "a", "xx", "b"], selected: 4)
        let chosen = FinderOrder.windowsForOrdering(onScreen: [], remembered: [w(14)], all: allUserWindows,
                                                    rowIDs: Set(userRows.compactMap { $0.id }))
        XCTAssertEqual(chosen.windows, [w(14)])
        XCTAssertEqual(chosen.source, .remembered)
        let r = FinderOrder.order(rows: userRows, windows: chosen.windows, tabBars: [rememberedBar])
        XCTAssertEqual(r.paths, ["/Users/xx/", "/p/b/", "/p/xx0/", "/p/xx1/", "/p/xx2/", "/p/a/"])
    }

    // Snapshot replacement (spec 5.8, remembered Finder state): a capture during a Space switch can
    // see the same windows but read fewer tab bars (one bar per standard window when complete).

    func testKeepsStoredSnapshotWhenSameWindowsReadFewerBars() {
        XCTAssertTrue(FinderOrder.keepsStoredSnapshot(storedNumbers: [14, 20], storedBarCount: 2,
                                                      newNumbers: [14, 20], newBarCount: 1))
        XCTAssertTrue(FinderOrder.keepsStoredSnapshot(storedNumbers: [14, 20], storedBarCount: 2,
                                                      newNumbers: [14, 20], newBarCount: 0))
    }

    func testReplacesStoredSnapshotWhenSameWindowsReadEqualOrMoreBars() {
        XCTAssertFalse(FinderOrder.keepsStoredSnapshot(storedNumbers: [14, 20], storedBarCount: 2,
                                                       newNumbers: [14, 20], newBarCount: 2))
        XCTAssertFalse(FinderOrder.keepsStoredSnapshot(storedNumbers: [14, 20], storedBarCount: 1,
                                                       newNumbers: [14, 20], newBarCount: 2))
    }

    func testReplacesStoredSnapshotWhenWindowsChanged() {
        // Another shown tab, another front-to-back order, a window less or more: replaced even with fewer bars.
        XCTAssertFalse(FinderOrder.keepsStoredSnapshot(storedNumbers: [14, 20], storedBarCount: 2,
                                                       newNumbers: [15, 20], newBarCount: 1))
        XCTAssertFalse(FinderOrder.keepsStoredSnapshot(storedNumbers: [14, 20], storedBarCount: 2,
                                                       newNumbers: [20, 14], newBarCount: 1))
        XCTAssertFalse(FinderOrder.keepsStoredSnapshot(storedNumbers: [14, 20], storedBarCount: 2,
                                                       newNumbers: [14], newBarCount: 1))
        XCTAssertFalse(FinderOrder.keepsStoredSnapshot(storedNumbers: [14], storedBarCount: 1,
                                                       newNumbers: [14, 20], newBarCount: 0))
    }

    func testReplacesWhenNothingStored() {
        XCTAssertFalse(FinderOrder.keepsStoredSnapshot(storedNumbers: nil, storedBarCount: 0,
                                                       newNumbers: [14], newBarCount: 0))
        XCTAssertFalse(FinderOrder.keepsStoredSnapshot(storedNumbers: nil, storedBarCount: 0,
                                                       newNumbers: [14], newBarCount: 1))
    }

    func testVisibleTabByTitleWhenIdsDoNotMatch() {
        let near = AXRect(x: 103, y: 97, width: 800, height: 603)      // within groupBoundsTolerance of F
        let rows = [row(1, 501, near, "a", "/a/"), row(2, 502, near, "b", "/b/"), row(3, nil, near, "c", "/c/")]
        let tabBar = TabBar(frame: AXRect(x: 100.5, y: 100, width: 800, height: 599.5), title: "b",
                            tabs: ["a", "b", "c"], selected: 1)
        let r = FinderOrder.order(rows: rows, windows: [ScreenWindow(number: 77, frame: F)], tabBars: [tabBar])
        XCTAssertEqual(r.paths, ["/b/", "/c/", "/a/"])
    }

    func testDuplicateNamesKeepEveryFolder() {
        let rows = [row(1, 2, F, "src", "/y/src/"), row(2, 9, F, "top", "/top/"), row(3, 4, F, "src", "/x/src/")]
        let r = FinderOrder.order(rows: rows, windows: [ScreenWindow(number: 9, frame: F)],
                                  tabBars: [bar(F, ["top", "src", "src"], selected: 0)])
        XCTAssertEqual(r.paths, ["/top/", "/y/src/", "/x/src/"])
        XCTAssertEqual(r.paths.filter { $0 == "/x/src/" }.count, 1)
        XCTAssertEqual(r.paths.filter { $0 == "/y/src/" }.count, 1)
    }

    func testRowsWithoutPathParticipateButAreDropped() {
        let rows = [row(1, 21, F, "a", "/a/"), row(2, 22, F, "Recents", nil), row(3, 23, F, "b", "/b/")]
        let r = FinderOrder.order(rows: rows, windows: [ScreenWindow(number: 22, frame: F)],
                                  tabBars: [bar(F, ["a", "Recents", "b"], selected: 1)])
        XCTAssertEqual(r.paths, ["/b/", "/a/"])
    }

    func testOffScreenWindowRowsGoLast() {
        let rows = [row(1, 31, M, "m", "/m/"), row(2, 32, F, "x", "/x/"),
                    row(3, nil, nil, "n", "/n/"), row(4, 33, F, "y", "/y/")]
        let r = FinderOrder.order(rows: rows, windows: [ScreenWindow(number: 33, frame: F)],
                                  tabBars: [bar(F, ["x", "y"], selected: 1)])
        XCTAssertEqual(r.paths, ["/y/", "/x/", "/m/", "/n/"])
    }

    func testNormalizeNbspAndComposition() {
        XCTAssertEqual(FinderOrder.normalize("iCloud\u{00A0}Drive"), "iCloud Drive")
        let nfd = "cafe\u{301}", nfc = "caf\u{E9}"
        XCTAssertEqual(Array(FinderOrder.normalize(nfd).unicodeScalars), Array(nfc.unicodeScalars))
        XCTAssertEqual(FinderOrder.normalize(nfd), FinderOrder.normalize(nfc))
        // Tab title with NBSP still finds its row (otherwise "/ic/" would fall to the end).
        let rows = [row(1, 41, F, "v", "/v/"), row(2, 42, F, "zeta", "/z/"), row(3, 43, F, "iCloud Drive", "/ic/")]
        let r = FinderOrder.order(rows: rows, windows: [ScreenWindow(number: 41, frame: F)],
                                  tabBars: [bar(F, ["v", "iCloud\u{00A0}Drive", "zeta"], selected: 0)])
        XCTAssertEqual(r.paths, ["/v/", "/ic/", "/z/"])
    }
}
