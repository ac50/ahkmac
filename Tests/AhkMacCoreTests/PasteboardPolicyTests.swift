import XCTest
@testable import AhkMacCore

final class PasteboardPolicyTests: XCTestCase {
    func testEmpty() { XCTAssertEqual(PasteboardPolicy.plan(itemTypes: []), .empty) }
    func testConcealedAnywhere() {
        XCTAssertEqual(PasteboardPolicy.plan(itemTypes: [["public.utf8-plain-text"],
            ["org.nspasteboard.ConcealedType", "public.utf8-plain-text"]]), .concealed)
    }
    func testWordLinkTypesAndTheirPDFSkipped() {
        XCTAssertEqual(PasteboardPolicy.plan(itemTypes: [["public.rtf", "com.microsoft.Link-Source",
            "com.adobe.pdf", "com.microsoft.ObjectLink"], ["com.adobe.pdf"]]),
            .read([["public.rtf"], ["com.adobe.pdf"]]))
    }
    func testDynAndMarkersKept() {
        XCTAssertEqual(PasteboardPolicy.plan(itemTypes: [["dyn.ah62d4rv4gu8y", "org.nspasteboard.TransientType"]]),
                       .read([["dyn.ah62d4rv4gu8y", "org.nspasteboard.TransientType"]]))
    }
    func testEmptyAfterFilterItemKeptForIndexAlignment() {
        XCTAssertEqual(PasteboardPolicy.plan(itemTypes: [["com.microsoft.ObjectLink"], ["public.png"]]),
                       .read([[], ["public.png"]]))
    }

    private func outcome(_ plan: PasteboardPolicy.BackupPlan, listed: Int, saved: Int,
                         changed: Bool = false) -> PasteboardPolicy.Outcome {
        PasteboardPolicy.outcome(plan: plan, listedTypeCount: listed, savedPairCount: saved, changedDuringRead: changed)
    }

    func testOutcomeConcealedReadsNothingAndIsOk() {
        XCTAssertEqual(outcome(.concealed, listed: 2, saved: 0), .ok)
    }

    func testOutcomeListedTypesButNoDataIsNothingReadable() {
        XCTAssertEqual(outcome(.read([["public.png"]]), listed: 1, saved: 0), .nothingReadable)
        // Every listed type filtered out (Word link types only): still nothing readable.
        XCTAssertEqual(outcome(.read([[]]), listed: 1, saved: 0), .nothingReadable)
    }

    func testOutcomeChangeDuringReadTakesPrecedence() {
        XCTAssertEqual(outcome(.read([["public.png"]]), listed: 1, saved: 0, changed: true), .changedDuringRead)
        XCTAssertEqual(outcome(.read([["public.png"]]), listed: 1, saved: 1, changed: true), .changedDuringRead)
        XCTAssertEqual(outcome(.concealed, listed: 1, saved: 0, changed: true), .changedDuringRead)
        XCTAssertEqual(outcome(.empty, listed: 0, saved: 0, changed: true), .changedDuringRead)
    }

    func testOutcomeOkCases() {
        XCTAssertEqual(outcome(.empty, listed: 0, saved: 0), .ok)
        XCTAssertEqual(outcome(.read([["public.png"], ["public.rtf"]]), listed: 2, saved: 1), .ok)
        // Items that list no types at all hold no data: nothing to lose, ok.
        XCTAssertEqual(outcome(.read([[]]), listed: 0, saved: 0), .ok)
    }
}
