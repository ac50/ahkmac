import XCTest
@testable import AhkMacCore

final class GoToLocatorTests: XCTestCase {
    private let goTo = GoToMatch(sheet: 5, field: 6, byIdentifier: true)

    /// W=1 {AXWindow, AXStandardWindow}; panel 2 {AXSheet, save-panel} under 1;
    /// name field 3 {AXTextField, saveAsNameTextField} under 2.
    private func baseTree() -> FakeAXTree {
        let t = FakeAXTree()
        t.add(1, role: "AXWindow", subrole: "AXStandardWindow")
        t.add(2, role: AXNames.sheet, identifier: AXNames.savePanel, parent: 1)
        t.add(3, role: AXNames.textField, identifier: AXNames.saveAsNameTextField, parent: 2)
        return t
    }

    /// Base tree plus Go To sheet 5 {AXSheet, GoToWindow} under 2 and field 6 {AXTextField, PathTextField} under 5.
    private func goToTree(fieldSubrole: String? = nil) -> FakeAXTree {
        let t = baseTree()
        t.add(5, role: AXNames.sheet, identifier: AXNames.goToWindow, parent: 2)
        t.add(6, role: AXNames.textField, subrole: fieldSubrole, identifier: AXNames.pathTextField, parent: 5)
        return t
    }

    /// Go To tree with field 6 focused, focused element 6, value "/a/b/".
    private func readyTree() -> FakeAXTree {
        let t = goToTree()
        t.focusedFlags[6] = true
        t.focusedEl = .value(6)
        t.values[6] = "/a/b/"
        return t
    }

    /// Base tree plus an unidentified new sheet 7 under 2.
    private func newSheetTree() -> FakeAXTree {
        let t = baseTree()
        t.add(7, role: AXNames.sheet, parent: 2)
        return t
    }

    /// Go To tree plus table 10 under 5, row 11 under 10 (selected), static text 12 "~/Docs" under 11.
    private func suggestionTree() -> FakeAXTree {
        let t = goToTree()
        t.add(10, role: AXNames.table, parent: 5)
        t.add(11, role: "AXRow", parent: 10)
        t.add(12, role: AXNames.staticText, parent: 11)
        t.values[12] = "~/Docs"
        t.selected[10] = [11]
        return t
    }

    private func locate(_ t: FakeAXTree, baseline: [Int]?, fallback: Bool) -> GoToMatch<Int>? {
        GoToLocator.locate(reader: t, panel: 2, window: 1, baseline: baseline, allowFallback: fallback)
    }

    private func isTarget(_ t: FakeAXTree, _ m: GoToMatch<Int>, _ expected: String?) -> Bool {
        GoToLocator.targetCheck(reader: t, panel: 2, window: 1, match: m, expectedValue: expected).isSatisfied
    }

    private func check(_ t: FakeAXTree, _ m: GoToMatch<Int>, _ expected: String?) -> TargetCheck {
        GoToLocator.targetCheck(reader: t, panel: 2, window: 1, match: m, expectedValue: expected)
    }

    private func isClosed(_ t: FakeAXTree, _ m: GoToMatch<Int>) -> Bool? {
        GoToLocator.closeCheck(reader: t, panel: 2, window: 1, match: m).closed
    }

    private func closeCheck(_ t: FakeAXTree, _ m: GoToMatch<Int>) -> CloseCheck {
        GoToLocator.closeCheck(reader: t, panel: 2, window: 1, match: m)
    }

    // MARK: - locate

    func testFindsGoToByIdentifier() {
        let t = goToTree()
        XCTAssertEqual(locate(t, baseline: nil, fallback: false), GoToMatch(sheet: 5, field: 6, byIdentifier: true))
        XCTAssertEqual(locate(t, baseline: [3], fallback: true), GoToMatch(sheet: 5, field: 6, byIdentifier: true))
    }

    func testFocusedGoToUnderPanelFound() {
        let t = baseTree()
        t.add(5, role: AXNames.sheet, identifier: AXNames.goToWindow)
        t.parentOf[5] = 2
        t.add(6, role: AXNames.textField, identifier: AXNames.pathTextField, parent: 5)
        t.focused = .value(5)
        XCTAssertEqual(t.childrenOf[2], [3])   // 5 is not among the panel's children
        XCTAssertEqual(locate(t, baseline: nil, fallback: false), GoToMatch(sheet: 5, field: 6, byIdentifier: true))
    }

    func testFocusedGoToOfOtherTreeRejected() {
        let t = baseTree()
        t.add(20, role: "AXWindow")   // e.g. Finder's own window
        t.add(9, role: AXNames.sheet, identifier: AXNames.goToWindow, parent: 20)
        t.add(19, role: AXNames.textField, identifier: AXNames.pathTextField, parent: 9)
        t.focused = .value(9)
        XCTAssertNil(locate(t, baseline: nil, fallback: false))
        XCTAssertNil(locate(t, baseline: [3], fallback: true))
    }

    func testFocusedGoToParentHopLimit() {
        // Chain W ← groups ← 5: reaching W in exactly parentHops hops counts; one more hop does not.
        let hops = FinderFolderTuning.parentHops
        for groups in [hops - 1, hops] {
            let t = baseTree()
            var top = 1
            for i in 0..<groups { top = t.add(30 + i, role: "AXGroup", parent: top) }
            t.add(5, role: AXNames.sheet, identifier: AXNames.goToWindow, parent: top)
            t.add(6, role: AXNames.textField, identifier: AXNames.pathTextField, parent: 5)
            t.focused = .value(5)
            let expected: GoToMatch<Int>? = groups < hops ? GoToMatch(sheet: 5, field: 6, byIdentifier: true) : nil
            XCTAssertEqual(locate(t, baseline: nil, fallback: false), expected, "groups between W and 5: \(groups)")
        }
    }

    func testPathTextFieldWithSearchSubroleAccepted() {
        let t = goToTree(fieldSubrole: AXNames.searchField)
        XCTAssertEqual(locate(t, baseline: nil, fallback: false), GoToMatch(sheet: 5, field: 6, byIdentifier: true))
    }

    func testGoToSheetNameFieldNeverAccepted() {
        // Rule 1: saveAsNameTextField is rejected even inside a GoToWindow sheet with fallback on.
        let t = baseTree()
        t.add(5, role: AXNames.sheet, identifier: AXNames.goToWindow, parent: 2)
        t.add(6, role: AXNames.textField, identifier: AXNames.saveAsNameTextField, parent: 5)
        XCTAssertNil(locate(t, baseline: [3], fallback: true))
    }

    func testGoToSheetPlainFieldNeedsFallback() {
        // Rule 3 (single plain text field / combo box) only for an identifier-matched dialog.
        let t = baseTree()
        t.add(5, role: AXNames.sheet, identifier: AXNames.goToWindow, parent: 2)
        t.add(6, role: AXNames.comboBox, parent: 5)
        XCTAssertNil(locate(t, baseline: nil, fallback: false))
        XCTAssertEqual(locate(t, baseline: nil, fallback: true), GoToMatch(sheet: 5, field: 6, byIdentifier: true))
    }

    func testStructuralFallbackNewSheet() {
        let t = newSheetTree()
        t.add(8, role: AXNames.textField, parent: 7)
        XCTAssertEqual(locate(t, baseline: [3], fallback: true), GoToMatch(sheet: 7, field: 8, byIdentifier: false))
    }

    func testFallbackIgnoresBaselineSheet() {
        let t = newSheetTree()
        t.add(8, role: AXNames.textField, parent: 7)
        XCTAssertNil(locate(t, baseline: [3, 7], fallback: true))
    }

    func testFallbackDisabledForSupplementaryMatch() {
        let t = newSheetTree()
        t.add(8, role: AXNames.textField, parent: 7)
        XCTAssertNil(locate(t, baseline: [3], fallback: false))
    }

    func testFallbackRejectsSearchAndNameFields() {
        let t = newSheetTree()
        t.add(8, role: AXNames.textField, subrole: AXNames.searchField, parent: 7)
        t.add(9, role: AXNames.textField, identifier: AXNames.saveAsNameTextField, parent: 7)
        XCTAssertNil(locate(t, baseline: [3], fallback: true))
    }

    func testFallbackNameFieldCountsTowardsUniqueness() {
        // Rule 3 counts the name field: name field + one plain field = two candidates → rule 4 reject.
        let t = newSheetTree()
        t.add(8, role: AXNames.textField, identifier: AXNames.saveAsNameTextField, parent: 7)
        t.add(9, role: AXNames.textField, parent: 7)
        XCTAssertNil(locate(t, baseline: [3], fallback: true))
        let u = newSheetTree()   // same, plain field first
        u.add(9, role: AXNames.textField, parent: 7)
        u.add(8, role: AXNames.textField, identifier: AXNames.saveAsNameTextField, parent: 7)
        XCTAssertNil(locate(u, baseline: [3], fallback: true))
        let v = baseTree()   // same rule inside an identified sheet
        v.add(5, role: AXNames.sheet, identifier: AXNames.goToWindow, parent: 2)
        v.add(6, role: AXNames.textField, identifier: AXNames.saveAsNameTextField, parent: 5)
        v.add(8, role: AXNames.comboBox, parent: 5)
        XCTAssertNil(locate(v, baseline: nil, fallback: true))
    }

    func testFallbackRejectsTwoTextFields() {
        let t = newSheetTree()
        t.add(8, role: AXNames.textField, parent: 7)
        t.add(9, role: AXNames.textField, parent: 7)
        XCTAssertNil(locate(t, baseline: [3], fallback: true))
    }

    func testNoBaselineMeansNoFallback() {
        let t = newSheetTree()
        t.add(8, role: AXNames.textField, parent: 7)
        XCTAssertNil(locate(t, baseline: nil, fallback: true))
    }

    func testFieldSearchBounds() {
        let match = GoToMatch(sheet: 5, field: 6, byIdentifier: true)
        let depth = FinderFolderTuning.goToSearchDepth
        for level in [depth, depth + 1] {
            let t = baseTree()
            t.add(5, role: AXNames.sheet, identifier: AXNames.goToWindow, parent: 2)
            var top = 5
            for i in 1..<level { top = t.add(100 + i, role: "AXGroup", parent: top) }
            t.add(6, role: AXNames.textField, identifier: AXNames.pathTextField, parent: top)
            XCTAssertEqual(locate(t, baseline: nil, fallback: false), level <= depth ? match : nil, "field at depth \(level)")
        }
        let nodes = FinderFolderTuning.goToSearchNodes
        for before in [nodes - 1, nodes] {
            let t = baseTree()
            t.add(5, role: AXNames.sheet, identifier: AXNames.goToWindow, parent: 2)
            for i in 0..<before { t.add(200 + i, role: "AXGroup", parent: 5) }
            t.add(6, role: AXNames.textField, identifier: AXNames.pathTextField, parent: 5)
            XCTAssertEqual(locate(t, baseline: nil, fallback: false), before < nodes ? match : nil, "\(before) nodes before")
        }
    }

    func testReadFailureReturnsNil() {
        let t = goToTree()
        t.failing[2] = .timeout
        XCTAssertNil(locate(t, baseline: nil, fallback: false))
        let u = goToTree()
        u.failing[6] = .gone
        XCTAssertNil(locate(u, baseline: nil, fallback: false))
        let v = goToTree()
        v.focused = .failed(.failure(AXErrorCodes.failure))
        XCTAssertNil(locate(v, baseline: nil, fallback: false))
    }

    func testSheetChildren() {
        XCTAssertEqual(GoToLocator.sheetChildren(reader: baseTree(), of: 2), [])
        let t = newSheetTree()
        t.add(8, role: "AXGroup", parent: 2)
        t.add(9, role: AXNames.sheet, parent: 7)   // grandchild: not counted
        XCTAssertEqual(GoToLocator.sheetChildren(reader: t, of: 2), [7])
        t.failing[8] = .timeout
        XCTAssertNil(GoToLocator.sheetChildren(reader: t, of: 2))
        let u = baseTree()
        u.failing[2] = .failure(AXErrorCodes.failure)
        XCTAssertNil(GoToLocator.sheetChildren(reader: u, of: 2))
    }

    // MARK: - locateOrBaseline

    /// `locateOrBaseline` on one copy of the tree against the two calls it replaces on another:
    /// `locate(baseline: nil)`, then `sheetChildren` when that finds nothing. Also checks the
    /// expected result, and that the single pass makes no more reader calls than the two.
    private func assertOnePass(_ label: String, fallback: Bool = false, match: GoToMatch<Int>?, baseline: [Int]?,
                               line: UInt = #line, _ make: () -> FakeAXTree) {
        let two = make()
        let located = GoToLocator.locate(reader: two, panel: 2, window: 1, baseline: nil, allowFallback: fallback)
        let sheets = located == nil ? GoToLocator.sheetChildren(reader: two, of: 2) : nil
        let one = make()
        let got = GoToLocator.locateOrBaseline(reader: one, panel: 2, window: 1, allowFallback: fallback)
        XCTAssertEqual(got.match, located, "\(label): match vs locate", line: line)
        XCTAssertEqual(got.baseline, sheets, "\(label): baseline vs sheetChildren", line: line)
        XCTAssertEqual(got.match, match, "\(label): match", line: line)
        XCTAssertEqual(got.baseline, baseline, "\(label): baseline", line: line)
        XCTAssertLessThanOrEqual(one.calls, two.calls, "\(label): reader calls", line: line)
    }

    /// Base tree plus a GoToWindow sheet 5 under 2 with no field at all.
    private func goToWithoutFieldTree() -> FakeAXTree {
        let t = baseTree()
        t.add(5, role: AXNames.sheet, identifier: AXNames.goToWindow, parent: 2)
        return t
    }

    /// Base tree plus a focused GoToWindow sheet 5 whose parent is 2 but which is not among 2's children.
    private func focusedGoToTree() -> FakeAXTree {
        let t = baseTree()
        t.add(5, role: AXNames.sheet, identifier: AXNames.goToWindow)
        t.parentOf[5] = 2
        t.focused = .value(5)
        return t
    }

    func testLocateOrBaselineFound() {
        for fallback in [false, true] {
            assertOnePass("Go To child", fallback: fallback, match: goTo, baseline: nil) { goToTree() }
            assertOnePass("focused Go To", fallback: fallback, match: goTo, baseline: nil) {
                let t = focusedGoToTree()
                t.add(6, role: AXNames.textField, identifier: AXNames.pathTextField, parent: 5)
                return t
            }
        }
        // Rule ③ field: only with fallback.
        let comboBox = { () -> FakeAXTree in
            let t = self.goToWithoutFieldTree()
            t.add(6, role: AXNames.comboBox, parent: 5)
            return t
        }
        assertOnePass("combo box, no fallback", match: nil, baseline: [5], comboBox)
        assertOnePass("combo box, fallback", fallback: true, match: goTo, baseline: nil, comboBox)
    }

    func testLocateOrBaselineNotFound() {
        for fallback in [false, true] {
            assertOnePass("no Go To", fallback: fallback, match: nil, baseline: []) { baseTree() }
            // A new unidentified sheet: no fallback without a baseline, so it only joins the baseline.
            assertOnePass("new sheet", fallback: fallback, match: nil, baseline: [7]) {
                let t = newSheetTree()
                t.add(8, role: AXNames.textField, parent: 7)
                return t
            }
            assertOnePass("focused Go To of another tree", fallback: fallback, match: nil, baseline: []) {
                let t = baseTree()
                t.add(20, role: "AXWindow")
                t.add(9, role: AXNames.sheet, identifier: AXNames.goToWindow, parent: 20)
                t.add(19, role: AXNames.textField, identifier: AXNames.pathTextField, parent: 9)
                t.focused = .value(9)
                return t
            }
        }
    }

    func testLocateOrBaselineGoToWithoutPathField() {
        // The GoToWindow sheet is found but has no path field: the baseline comes from the same children.
        for fallback in [false, true] {
            assertOnePass("Go To child without field", fallback: fallback, match: nil, baseline: [5, 7]) {
                let t = goToWithoutFieldTree()
                t.add(7, role: AXNames.sheet, parent: 2)
                return t
            }
            // Only the first GoToWindow child is tried, as in `locate`.
            assertOnePass("second Go To child has the field", fallback: fallback, match: nil, baseline: [5, 9]) {
                let t = goToWithoutFieldTree()
                t.add(9, role: AXNames.sheet, identifier: AXNames.goToWindow, parent: 2)
                t.add(10, role: AXNames.textField, identifier: AXNames.pathTextField, parent: 9)
                return t
            }
            // A focused Go To sheet without a field ends the search before the children.
            assertOnePass("focused Go To without field", fallback: fallback, match: nil, baseline: [9]) {
                let t = focusedGoToTree()
                t.add(9, role: AXNames.sheet, identifier: AXNames.goToWindow, parent: 2)
                t.add(10, role: AXNames.textField, identifier: AXNames.pathTextField, parent: 9)
                return t
            }
        }
    }

    func testLocateOrBaselineReadFailures() {
        assertOnePass("focused window unreadable", match: nil, baseline: [5]) {
            let t = goToTree()
            t.focused = .failed(.failure(AXErrorCodes.failure))
            return t
        }
        assertOnePass("focused Go To info unreadable", match: nil, baseline: []) {
            let t = focusedGoToTree()
            t.add(6, role: AXNames.textField, identifier: AXNames.pathTextField, parent: 5)
            t.failing[5] = .timeout
            return t
        }
        assertOnePass("panel children unreadable", match: nil, baseline: nil) {
            let t = goToTree()
            t.failing[2] = .timeout
            return t
        }
        assertOnePass("child before the Go To sheet unreadable", match: nil, baseline: nil) {
            let t = goToTree()
            t.failing[3] = .timeout
            return t
        }
        assertOnePass("child after a Go To sheet with field unreadable", match: goTo, baseline: nil) {
            let t = goToTree()
            t.add(7, role: AXNames.sheet, parent: 2)
            t.failing[7] = .timeout
            return t
        }
        assertOnePass("child after a Go To sheet without field unreadable", match: nil, baseline: nil) {
            let t = goToWithoutFieldTree()
            t.add(7, role: AXNames.sheet, parent: 2)
            t.failing[7] = .timeout
            return t
        }
        assertOnePass("Go To field unreadable", match: nil, baseline: [5]) {
            let t = goToTree()
            t.failing[6] = .gone
            return t
        }
    }

    // MARK: - targetCheck

    func testFieldIsTarget() {
        var t = readyTree()
        XCTAssertTrue(isTarget(t, goTo, "/a/b/"))
        XCTAssertFalse(isTarget(t, goTo, "/x/"))

        t = readyTree()
        t.focusedEl = .value(3)   // the Save panel's name field
        XCTAssertFalse(isTarget(t, goTo, "/a/b/"))

        t = readyTree()
        t.failing[6] = .timeout
        XCTAssertFalse(isTarget(t, goTo, "/a/b/"))

        t = readyTree()
        t.childrenOf[2] = [3]   // sheet 5 no longer under the panel ...
        t.focused = .value(1)   // ... and no longer the focused window
        XCTAssertFalse(isTarget(t, goTo, "/a/b/"))
    }

    func testFieldIsTargetValueAndFocusDetails() {
        var t = readyTree()
        XCTAssertTrue(isTarget(t, goTo, "/a/b"))   // trailing '/' ignored
        XCTAssertTrue(isTarget(t, goTo, nil))      // no value check

        t = readyTree()
        t.add(14, role: AXNames.textField, identifier: AXNames.pathTextField)
        t.focusedEl = .value(14)   // not the same element, but a PathTextField
        XCTAssertTrue(isTarget(t, goTo, "/a/b/"))

        t = readyTree()
        t.focusedEl = .value(15)   // no info at all
        XCTAssertFalse(isTarget(t, goTo, nil))

        t = readyTree()
        t.focusedFlags[6] = false
        XCTAssertFalse(isTarget(t, goTo, nil))

        t = readyTree()
        t.focusedFlags[6] = nil   // kAXFocused missing
        XCTAssertFalse(isTarget(t, goTo, nil))

        t = readyTree()
        t.focusedEl = .missing
        XCTAssertFalse(isTarget(t, goTo, nil))

        t = readyTree()
        t.focusedEl = .failed(.timeout)
        XCTAssertFalse(isTarget(t, goTo, nil))

        t = readyTree()
        t.values[6] = nil   // value missing
        XCTAssertFalse(isTarget(t, goTo, "/a/b/"))

        t = readyTree()
        t.failing[2] = .timeout   // re-find unreadable
        XCTAssertFalse(isTarget(t, goTo, "/a/b/"))
    }

    func testPathTextFieldOfAnotherProcessIsNotTheTarget() {
        // E.g. Finder's own Go To field, focused after ⌘Tab: identifier alone is not enough.
        var t = readyTree()
        t.add(14, role: AXNames.textField, identifier: AXNames.pathTextField)
        t.pids[14] = 2
        t.focusedEl = .value(14)
        XCTAssertFalse(isTarget(t, goTo, "/a/b/"))
        XCTAssertEqual(check(t, goTo, "/a/b/"), TargetCheck(failed: .focusedElement))

        t = readyTree()   // the field itself is matched by element, not by pid
        t.pids[6] = 7
        XCTAssertTrue(isTarget(t, goTo, "/a/b/"))

        t = readyTree()   // a PathTextField of the field's own process still counts
        t.add(14, role: AXNames.textField, identifier: AXNames.pathTextField)
        t.pids[14] = 7
        t.pids[6] = 7
        t.focusedEl = .value(14)
        XCTAssertTrue(isTarget(t, goTo, "/a/b/"))
    }

    func testUnreadablePidIsNotTheTarget() {
        let t = readyTree()
        t.add(14, role: AXNames.textField, identifier: AXNames.pathTextField)
        t.focusedEl = .value(14)
        t.failing[14] = .failure(AXErrorCodes.failure)   // info fails first: unreadable focus
        XCTAssertFalse(isTarget(t, goTo, "/a/b/"))
        XCTAssertEqual(check(t, goTo, "/a/b/"),
                       TargetCheck(failed: .focusedElement, error: .failure(AXErrorCodes.failure)))

        let u = readyTree()   // only the pid read fails
        u.add(14, role: AXNames.textField, identifier: AXNames.pathTextField)
        u.focusedEl = .value(14)
        u.failingPids[14] = .failure(AXErrorCodes.failure)
        XCTAssertFalse(isTarget(u, goTo, "/a/b/"))
        XCTAssertEqual(check(u, goTo, "/a/b/"),
                       TargetCheck(failed: .focusedElement, error: .failure(AXErrorCodes.failure)))

        let v = readyTree()   // the field's own pid unreadable
        v.add(14, role: AXNames.textField, identifier: AXNames.pathTextField)
        v.focusedEl = .value(14)
        v.failingPids[6] = .timeout
        XCTAssertFalse(isTarget(v, goTo, "/a/b/"))
    }

    func testTargetCheckNamesTheFailedPart() {
        XCTAssertEqual(check(readyTree(), goTo, "/a/b/"), .satisfied)
        XCTAssertEqual(check(readyTree(), goTo, nil), .satisfied)

        var t = readyTree()
        t.childrenOf[2] = [3]
        XCTAssertEqual(check(t, goTo, "/a/b/"), TargetCheck(failed: .sheet))

        t = readyTree()
        t.failing[2] = .timeout
        XCTAssertEqual(check(t, goTo, "/a/b/"), TargetCheck(failed: .sheet, error: .timeout))

        t = readyTree()
        t.focusedFlags[6] = false
        XCTAssertEqual(check(t, goTo, "/a/b/"), TargetCheck(failed: .fieldFocus))

        t = readyTree()
        t.failing[6] = .timeout
        XCTAssertEqual(check(t, goTo, "/a/b/"), TargetCheck(failed: .fieldFocus, error: .timeout))

        t = readyTree()
        t.focusedEl = .value(3)
        XCTAssertEqual(check(t, goTo, "/a/b/"), TargetCheck(failed: .focusedElement))

        t = readyTree()
        t.focusedEl = .failed(.timeout)
        XCTAssertEqual(check(t, goTo, "/a/b/"), TargetCheck(failed: .focusedElement, error: .timeout))

        t = readyTree()
        XCTAssertEqual(check(t, goTo, "/x/"), TargetCheck(failed: .value))

        t = readyTree()
        t.values[6] = nil
        XCTAssertEqual(check(t, goTo, "/a/b/"), TargetCheck(failed: .value))
    }

    func testFieldIsTargetReFindsAnyGoToSheet() {
        // Rule-3 field in an identified sheet: the re-find needs only a GoToWindow sheet.
        let t = baseTree()
        t.add(5, role: AXNames.sheet, identifier: AXNames.goToWindow, parent: 2)
        t.add(6, role: AXNames.textField, parent: 5)
        t.focusedFlags[6] = true
        t.focusedEl = .value(6)
        t.values[6] = "/a/"
        guard let m = locate(t, baseline: nil, fallback: true) else { return XCTFail("not located") }
        XCTAssertTrue(isTarget(t, m, "/a/"))
        XCTAssertEqual(isClosed(t, m), false)
    }

    func testStructuralMatchChecks() {
        let make = { () -> FakeAXTree in
            let t = self.newSheetTree()
            t.add(8, role: AXNames.textField, parent: 7)
            t.focusedFlags[8] = true
            t.focusedEl = .value(8)
            t.values[8] = "/a/"
            return t
        }
        let m = GoToMatch(sheet: 7, field: 8, byIdentifier: false)
        var t = make()
        XCTAssertTrue(isTarget(t, m, "/a/"))
        XCTAssertEqual(isClosed(t, m), false)

        t = make()
        t.childrenOf[2] = [3]
        XCTAssertFalse(isTarget(t, m, "/a/"))
        XCTAssertEqual(isClosed(t, m), true)
    }

    // MARK: - closeCheck

    func testIsClosed() {
        var t = goToTree()
        XCTAssertEqual(isClosed(t, goTo), false)

        t = goToTree()
        t.childrenOf[2] = [3]
        t.focused = .value(1)
        XCTAssertEqual(isClosed(t, goTo), true)

        t = goToTree()
        t.failing[5] = .gone
        XCTAssertEqual(isClosed(t, goTo), true)

        t = goToTree()
        t.failing[5] = .timeout
        XCTAssertNil(isClosed(t, goTo))
    }

    func testIsClosedDetails() {
        var t = goToTree()
        t.childrenOf[2] = [3]
        t.focused = .value(5)   // still the focused window, parent 2
        XCTAssertEqual(isClosed(t, goTo), false)

        t = goToTree()
        t.failing[6] = .gone   // field invalidated (spec 5.4 step 9)
        XCTAssertEqual(isClosed(t, goTo), true)

        t = goToTree()
        t.failing[2] = .timeout   // re-find timed out: unknown
        XCTAssertNil(isClosed(t, goTo))

        t = goToTree()
        t.failing[5] = .failure(AXErrorCodes.failure)
        XCTAssertNil(isClosed(t, goTo))
    }

    func testIsClosedFallsBackToTheReFind() {
        // The old sheet fails with an error other than InvalidUIElement and is no longer found: closed.
        var t = goToTree()
        t.failing[5] = .failure(AXErrorCodes.failure)
        t.childrenOf[2] = [3]
        XCTAssertEqual(isClosed(t, goTo), true)
        XCTAssertEqual(closeCheck(t, goTo), CloseCheck(closed: true, oldElementError: .failure(AXErrorCodes.failure)))

        // The old sheet times out while still among the panel's children: the re-find reads it
        // too and fails, so unknown.
        t = goToTree()
        t.failing[5] = .timeout
        XCTAssertNil(isClosed(t, goTo))
        XCTAssertEqual(closeCheck(t, goTo), CloseCheck(closed: nil, oldElementError: .timeout))

        // The old field times out while the sheet is still found: not closed.
        t = goToTree()
        t.failing[6] = .timeout
        XCTAssertEqual(isClosed(t, goTo), false)
        XCTAssertEqual(closeCheck(t, goTo), CloseCheck(closed: false, oldElementError: .timeout))

        // The old field fails and the sheet is no longer found: closed.
        t = goToTree()
        t.failing[6] = .failure(-25211)
        t.childrenOf[2] = [3]
        XCTAssertEqual(isClosed(t, goTo), true)

        // A timeout on the sheet does not hide an invalidated field.
        t = goToTree()
        t.failing[5] = .timeout
        t.failing[6] = .gone
        XCTAssertEqual(closeCheck(t, goTo), CloseCheck(closed: true, oldElementError: .gone))

        // Both old elements answer: no error to report.
        XCTAssertEqual(closeCheck(goToTree(), goTo), CloseCheck(closed: false, oldElementError: nil))
    }

    func testIsClosedStructuralReFindIgnoresOldSheetErrors() {
        // A structural match is re-found by element among the panel's children, without reading it.
        let m = GoToMatch(sheet: 7, field: 8, byIdentifier: false)
        let t = newSheetTree()
        t.add(8, role: AXNames.textField, parent: 7)
        t.failing[7] = .timeout
        XCTAssertEqual(closeCheck(t, m), CloseCheck(closed: false, oldElementError: .timeout))
        t.childrenOf[2] = [3]
        XCTAssertEqual(closeCheck(t, m), CloseCheck(closed: true, oldElementError: .timeout))
    }

    // MARK: - suggestion

    func testSuggestion() {
        var t = suggestionTree()
        XCTAssertEqual(GoToLocator.suggestion(reader: t, sheet: 5), .selected("~/Docs"))

        t = suggestionTree()
        t.selected[10] = []
        XCTAssertEqual(GoToLocator.suggestion(reader: t, sheet: 5), .noSelection)

        t = goToTree()   // no table
        XCTAssertEqual(GoToLocator.suggestion(reader: t, sheet: 5), .unknown)

        t = suggestionTree()
        t.failing[10] = .timeout
        XCTAssertEqual(GoToLocator.suggestion(reader: t, sheet: 5), .unknown)
    }

    func testSuggestionDetails() {
        var t = suggestionTree()
        t.selected[10] = nil   // AXSelectedRows missing
        XCTAssertEqual(GoToLocator.suggestion(reader: t, sheet: 5), .noSelection)

        t = suggestionTree()
        t.failing[12] = .timeout   // row text unreadable
        XCTAssertEqual(GoToLocator.suggestion(reader: t, sheet: 5), .unknown)

        t = suggestionTree()
        t.values[12] = nil
        XCTAssertEqual(GoToLocator.suggestion(reader: t, sheet: 5), .unknown)

        t = goToTree()   // outline, row → cell → text
        t.add(10, role: AXNames.outline, parent: 5)
        t.add(11, role: "AXRow", parent: 10)
        t.add(13, role: "AXCell", parent: 11)
        t.add(12, role: AXNames.staticText, parent: 13)
        t.values[12] = "/tmp"
        t.selected[10] = [11]
        XCTAssertEqual(GoToLocator.suggestion(reader: t, sheet: 5), .selected("/tmp"))
    }

    // MARK: - closeButton

    func testCloseButton() {
        var t = goToTree()
        t.add(13, role: AXNames.button, identifier: AXNames.closeButton, parent: 5)
        XCTAssertEqual(GoToLocator.closeButton(reader: t, sheet: 5), 13)

        t = goToTree()
        t.add(13, role: AXNames.button, parent: 5)
        XCTAssertEqual(GoToLocator.closeButton(reader: t, sheet: 5), 13)

        t = goToTree()
        t.add(13, role: AXNames.button, parent: 5)
        t.add(14, role: AXNames.button, parent: 5)
        XCTAssertNil(GoToLocator.closeButton(reader: t, sheet: 5))
    }

    func testCloseButtonDetails() {
        var t = goToTree()
        t.add(14, role: AXNames.button, parent: 5)
        t.add(13, role: AXNames.button, identifier: AXNames.closeButton, parent: 5)
        XCTAssertEqual(GoToLocator.closeButton(reader: t, sheet: 5), 13)   // identifier beats position

        t = goToTree()   // no button at all
        XCTAssertNil(GoToLocator.closeButton(reader: t, sheet: 5))

        t = goToTree()
        t.add(13, role: AXNames.button, parent: 5)
        t.failing[5] = .gone
        XCTAssertNil(GoToLocator.closeButton(reader: t, sheet: 5))
    }
}
