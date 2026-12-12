import XCTest
@testable import AhkMacCore

final class DialogProbeTests: XCTestCase {
    private func probe(_ t: FakeAXTree, os: Int, tighten: Int?) -> ProbeOutcome<Int> {
        DialogProbe.run(reader: t, now: t.now, budget: 0.15, osMajor: os, identifierOnlyFromMajor: tighten)
    }

    func testClassify() {
        XCTAssertNil(AXErrorCodes.classify(0))
        XCTAssertEqual(AXErrorCodes.classify(-25212), .missing)   // NoValue
        XCTAssertEqual(AXErrorCodes.classify(-25205), .missing)   // AttributeUnsupported
        XCTAssertEqual(AXErrorCodes.classify(-25204), .timeout)   // CannotComplete
        XCTAssertEqual(AXErrorCodes.classify(-25202), .gone)      // InvalidUIElement
        XCTAssertEqual(AXErrorCodes.classify(-25211), .failure(-25211))
    }

    func testAXFetchHelpers() throws {
        XCTAssertEqual(AXFetch<Int>.fromError(0), .missing)
        XCTAssertEqual(AXFetch<Int>.fromError(-25212), .missing)
        XCTAssertEqual(AXFetch<Int>.fromError(-25205), .missing)
        XCTAssertEqual(AXFetch<Int>.fromError(-25204), .failed(.timeout))
        XCTAssertEqual(AXFetch<Int>.fromError(-25202), .failed(.gone))
        XCTAssertEqual(AXFetch<Int>.fromError(-25211), .failed(.failure(-25211)))

        XCTAssertEqual(try AXFetch.value(3).get(), 3)
        XCTAssertNil(try AXFetch<Int>.missing.get())
        XCTAssertThrowsError(try AXFetch<Int>.failed(.timeout).get()) {
            XCTAssertEqual(($0 as? AXReadError)?.kind, .timeout)
        }

        let half: (Int) -> AXFetch<Int> = { $0 % 2 == 0 ? .value($0 / 2) : .missing }
        XCTAssertEqual(AXFetch.value(4).flatMap(half), .value(2))
        XCTAssertEqual(AXFetch.value(3).flatMap(half), .missing)
        XCTAssertEqual(AXFetch<Int>.missing.flatMap(half), .missing)
        XCTAssertEqual(AXFetch<Int>.failed(.gone).flatMap(half), .failed(.gone))
    }

    func testStandardWindowWithOpenPanelIdentifier() {
        let t = FakeAXTree()
        t.add(1, role: "AXWindow", subrole: "AXStandardWindow", identifier: "open-panel"); t.focused = .value(1)
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .dialog(.identifier)); XCTAssertEqual(o.candidate, 1)
        XCTAssertFalse(o.goToAlreadyOpen); XCTAssertTrue(o.isDialog)
        XCTAssertEqual(o.calls, 2)   // panel W: children not scanned
    }

    func testFocusedWindowIsPanelSheet() {
        let t = FakeAXTree()
        t.add(1, role: "AXSheet", identifier: "save-panel"); t.focused = .value(1)
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .dialog(.identifier)); XCTAssertEqual(o.candidate, o.window)
        XCTAssertEqual(o.candidate, 1); XCTAssertFalse(o.goToAlreadyOpen)
    }

    func testGoToWindowFocusedUsesParent() {
        let t = FakeAXTree()
        t.add(1, role: "AXWindow", subrole: "AXStandardWindow")
        t.add(2, role: "AXSheet", identifier: "save-panel", parent: 1)
        t.add(3, role: "AXSheet", identifier: "GoToWindow", parent: 2); t.focused = .value(3)
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .dialog(.identifier)); XCTAssertEqual(o.candidate, 2)
        XCTAssertTrue(o.goToAlreadyOpen); XCTAssertEqual(o.window, 2)
        XCTAssertEqual(o.windowInfo?.identifier, "save-panel")
    }

    func testDocumentWindowWithoutAttributesAndChildPanelSheet() {
        let t = FakeAXTree()
        t.add(1, role: "AXWindow"); t.focused = .value(1)
        t.add(2, role: "AXSheet", identifier: "save-panel", parent: 1)
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .dialog(.identifier)); XCTAssertEqual(o.candidate, 2)
        XCTAssertFalse(o.goToAlreadyOpen)
    }

    func testNestedPanelInsideOuterSheet() {
        let t = FakeAXTree()
        t.add(1, role: "AXWindow"); t.focused = .value(1)
        t.add(2, role: "AXSheet", parent: 1)
        t.add(3, role: "AXSheet", identifier: "open-panel", parent: 2)
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .dialog(.identifier)); XCTAssertEqual(o.candidate, 3)
        XCTAssertFalse(o.goToAlreadyOpen)
    }

    func testOuterSheetWithoutPanelIsSheetRole() {
        let t = FakeAXTree()
        t.add(1, role: "AXWindow"); t.focused = .value(1)
        t.add(2, role: "AXSheet", parent: 1)
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .dialog(.sheetRole)); XCTAssertEqual(o.candidate, 2)
        XCTAssertFalse(o.goToAlreadyOpen)
    }

    func testGoToChildIsNotCandidateButMarksOpen() {
        let t = FakeAXTree()
        t.add(1, role: "AXWindow", subrole: "AXDialog"); t.focused = .value(1)
        t.add(2, role: "AXSheet", identifier: "GoToWindow", parent: 1)
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .dialog(.dialogSubrole)); XCTAssertEqual(o.candidate, 1)
        XCTAssertTrue(o.goToAlreadyOpen)
    }

    func testDialogSubrole() {
        let t = FakeAXTree()
        t.add(1, role: "AXWindow", subrole: "AXDialog"); t.focused = .value(1)
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .dialog(.dialogSubrole)); XCTAssertEqual(o.candidate, 1)
        XCTAssertFalse(o.goToAlreadyOpen)
    }

    func testPlainWindowIsNotDialog() {
        let t = FakeAXTree()
        t.add(1, role: "AXWindow", subrole: "AXStandardWindow"); t.focused = .value(1)
        t.add(2, role: "AXToolbar", parent: 1)
        t.add(3, role: "AXGroup", parent: 1)
        t.add(4, role: "AXButton", subrole: "AXCloseButton", parent: 1)
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .notDialog); XCTAssertEqual(o.candidate, 1)
        XCTAssertFalse(o.goToAlreadyOpen); XCTAssertFalse(o.isDialog)
    }

    func testFocusedMissingFallsBackToMainWindow() {
        let t = FakeAXTree()
        t.add(1, role: "AXWindow", subrole: "AXStandardWindow", identifier: "open-panel"); t.main = .value(1)
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .dialog(.identifier)); XCTAssertEqual(o.candidate, 1)
        XCTAssertFalse(o.goToAlreadyOpen)
    }

    func testNoWindowIsNotDialog() {
        let t = FakeAXTree()
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .notDialog); XCTAssertNil(o.candidate)
        XCTAssertFalse(o.goToAlreadyOpen); XCTAssertEqual(o.calls, 2)
    }

    func testFocusedWindowTimeoutStopsAfterOneCall() {
        let t = FakeAXTree(); t.focused = .failed(.timeout)
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .timedOut); XCTAssertEqual(o.calls, 1)
    }

    func testChildReadFailureAborts() {
        let t = FakeAXTree()
        t.add(1, role: "AXWindow", subrole: "AXStandardWindow"); t.focused = .value(1)
        t.add(2, role: "AXGroup", parent: 1)
        t.add(3, role: "AXGroup", parent: 1); t.failing[3] = .failure(-25200)
        t.add(4, role: "AXSheet", identifier: "open-panel", parent: 1)
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .failed(-25200)); XCTAssertNil(o.candidate)
        XCTAssertFalse(o.goToAlreadyOpen)
    }

    func testSlowAppHitsBudgetAndStops() {
        let t = FakeAXTree(); t.callCost = 0.06
        t.add(1, role: "AXWindow", subrole: "AXStandardWindow"); t.focused = .value(1)
        for i in 2...11 { t.add(i, role: "AXGroup", parent: 1) }
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .budgetExceeded); XCTAssertLessThanOrEqual(t.now(), 0.15 + 0.06 + 1e-9)
        XCTAssertEqual(o.calls, 3)   // the call that crossed the budget counts; the refused one does not
    }

    func testChildScanCap() {
        let t = FakeAXTree()
        t.add(1, role: "AXWindow", subrole: "AXStandardWindow"); t.focused = .value(1)
        for i in 1...40 {
            t.add(100 + i, role: i == 36 ? "AXSheet" : "AXGroup", identifier: i == 36 ? "open-panel" : nil, parent: 1)
        }
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .notDialog); XCTAssertEqual(o.candidate, 1)
        XCTAssertFalse(o.goToAlreadyOpen)
        XCTAssertEqual(o.calls, 3 + FinderFolderTuning.maxChildren)   // focused, info(W), children(W), one info per child
    }

    func testIdentifierOnlyTightening() {
        let t = FakeAXTree()
        t.add(1, role: "AXWindow", subrole: "AXDialog"); t.focused = .value(1)
        let tightened = probe(t, os: 26, tighten: 26)
        XCTAssertEqual(tightened.reason, .notDialog); XCTAssertEqual(tightened.candidate, 1)
        XCTAssertFalse(tightened.goToAlreadyOpen)
        let older = probe(t, os: 15, tighten: 26)
        XCTAssertEqual(older.reason, .dialog(.dialogSubrole)); XCTAssertEqual(older.candidate, 1)
        XCTAssertFalse(older.goToAlreadyOpen)
    }

    func testGoToWindowWithoutParentIsNotDialog() {
        let t = FakeAXTree()
        t.add(3, role: "AXSheet", identifier: "GoToWindow"); t.focused = .value(3)
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .notDialog); XCTAssertNil(o.candidate)
        XCTAssertTrue(o.goToAlreadyOpen)
    }

    func testGoneWindowFailsWithInvalidElementCode() {
        let t = FakeAXTree()
        t.add(1, role: "AXWindow", subrole: "AXDialog"); t.focused = .value(1); t.failing[1] = .gone
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .failed(-25202)); XCTAssertNil(o.candidate)
        XCTAssertEqual(o.calls, 2)
    }

    func testChildWithMissingInfoIsSkipped() {
        let t = FakeAXTree()
        t.add(1, role: "AXWindow"); t.focused = .value(1)
        t.childrenOf[1] = [2]   // 2 has no info at all
        t.add(3, role: "AXSheet", identifier: "save-panel", parent: 1)
        let o = probe(t, os: 26, tighten: nil)
        XCTAssertEqual(o.reason, .dialog(.identifier)); XCTAssertEqual(o.candidate, 3)
        XCTAssertFalse(o.goToAlreadyOpen)
    }

    func testIsSameDialog() {
        let a = DialogIdentity(pid: 1, identifier: "open-panel", role: "AXWindow", frame: AXRect(x: 0, y: 0, width: 10, height: 10))
        XCTAssertTrue(DialogIdentity.isSameDialog(cfEqual: true, previous: a, current: a, secondsSinceLastJump: 99, previousGone: false))
        XCTAssertTrue(DialogIdentity.isSameDialog(cfEqual: false, previous: a, current: a, secondsSinceLastJump: 29, previousGone: false))
        XCTAssertFalse(DialogIdentity.isSameDialog(cfEqual: false, previous: a, current: a, secondsSinceLastJump: 31, previousGone: false))
        let noFrame = DialogIdentity(pid: 1, identifier: nil, role: "AXSheet", frame: nil)
        XCTAssertFalse(DialogIdentity.isSameDialog(cfEqual: false, previous: noFrame, current: noFrame, secondsSinceLastJump: 1, previousGone: false))
        // Within 30 s and not CFEqual: any differing attribute means a different dialog.
        let frame = AXRect(x: 0, y: 0, width: 10, height: 10)
        let different = [
            DialogIdentity(pid: 2, identifier: "open-panel", role: "AXWindow", frame: frame),
            DialogIdentity(pid: 1, identifier: "save-panel", role: "AXWindow", frame: frame),
            DialogIdentity(pid: 1, identifier: nil, role: "AXWindow", frame: frame),
            DialogIdentity(pid: 1, identifier: "open-panel", role: "AXSheet", frame: frame),
            DialogIdentity(pid: 1, identifier: "open-panel", role: "AXWindow", frame: AXRect(x: 5, y: 0, width: 10, height: 10)),
            DialogIdentity(pid: 1, identifier: "open-panel", role: "AXWindow", frame: AXRect(x: 0, y: 0, width: 10, height: 12)),
        ]
        for b in different {
            XCTAssertFalse(DialogIdentity.isSameDialog(cfEqual: false, previous: a, current: b, secondsSinceLastJump: 1, previousGone: false), "\(b)")
            XCTAssertFalse(DialogIdentity.isSameDialog(cfEqual: false, previous: b, current: a, secondsSinceLastJump: 1, previousGone: false), "\(b)")
        }
    }

    /// A dialog closed and reopened in the same place: its previous element reads as gone.
    func testIsSameDialogPreviousGone() {
        let a = DialogIdentity(pid: 1, identifier: "open-panel", role: "AXSheet", frame: AXRect(x: 0, y: 0, width: 10, height: 10))
        // Identical attributes within 30 s, but the previous dialog has closed: a new dialog.
        XCTAssertFalse(DialogIdentity.isSameDialog(cfEqual: false, previous: a, current: a, secondsSinceLastJump: 8, previousGone: true))
        // The previous element still answers: the attribute rule applies.
        XCTAssertTrue(DialogIdentity.isSameDialog(cfEqual: false, previous: a, current: a, secondsSinceLastJump: 8, previousGone: false))
        // CFEqual wins over a gone read.
        XCTAssertTrue(DialogIdentity.isSameDialog(cfEqual: true, previous: a, current: a, secondsSinceLastJump: 8, previousGone: true))
    }
}
