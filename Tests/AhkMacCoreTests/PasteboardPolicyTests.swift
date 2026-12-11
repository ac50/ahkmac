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
}
