import XCTest
@testable import AhkMacCore

final class FinderFolderTests: XCTestCase {
    func testParseFinderPaths() {
        XCTAssertEqual(FinderFolder.parseFinderPaths(""), [])
        XCTAssertEqual(FinderFolder.parseFinderPaths("/a/\n/b c/\n/a/\n/x.savedSearch\n/中文/\n\n"),
                       ["/a/", "/b c/", "/中文/"])
    }
    func testParseFinderPathsDropsLinesWithoutTrailingSlash() {
        XCTAssertEqual(FinderFolder.parseFinderPaths("/a/b.txt\n/a/\n/Users/u/notes.txt\n"), ["/a/"])
    }
    func testWithTrailingSlash() {
        XCTAssertEqual(FinderFolder.withTrailingSlash("/a"), "/a/")
        XCTAssertEqual(FinderFolder.withTrailingSlash("/a/"), "/a/")
    }
    func testFieldValueMatches() {
        XCTAssertTrue(FinderFolder.fieldValueMatches("/a/b", path: "/a/b/"))
        XCTAssertTrue(FinderFolder.fieldValueMatches("/a/b/", path: "/a/b/"))
        XCTAssertFalse(FinderFolder.fieldValueMatches("/a/bc/", path: "/a/b/"))
    }
    func testSameLocation() {
        XCTAssertTrue(FinderFolder.sameLocation(rowText: "~/x", path: "/Users/u/x/", home: "/Users/u"))
        XCTAssertTrue(FinderFolder.sameLocation(rowText: "/private/tmp", path: "/tmp/", home: "/Users/u"))
        XCTAssertTrue(FinderFolder.sameLocation(rowText: "/var/log/", path: "/private/var/log", home: "/Users/u"))
        XCTAssertFalse(FinderFolder.sameLocation(rowText: "/tmp2", path: "/tmp/", home: "/Users/u"))
    }
    func testCanonicallyEquivalentNamesMatch() {           // Review Focus 3
        let nfc = "/Users/u/caf\u{E9}/", nfd = "/Users/u/cafe\u{301}/"
        XCTAssertTrue(FinderFolder.fieldValueMatches(nfd, path: nfc))
        XCTAssertTrue(FinderFolder.sameLocation(rowText: nfd, path: nfc, home: "/Users/u"))
    }
    func testNextCycleIndex() {
        XCTAssertEqual(FinderFolder.nextCycleIndex(previous: nil, samePanel: false, step: 1, count: 3), 0)
        XCTAssertEqual(FinderFolder.nextCycleIndex(previous: 2, samePanel: false, step: 1, count: 3), 0)
        XCTAssertEqual(FinderFolder.nextCycleIndex(previous: 0, samePanel: true, step: 1, count: 3), 1)
        XCTAssertEqual(FinderFolder.nextCycleIndex(previous: 2, samePanel: true, step: 1, count: 3), 0)
        XCTAssertEqual(FinderFolder.nextCycleIndex(previous: 1, samePanel: true, step: 3, count: 3), 1)
        XCTAssertEqual(FinderFolder.nextCycleIndex(previous: 4, samePanel: true, step: 1, count: 2), 1) // 窗口变少
    }
    func testNextCycleIndexWithZeroCountIsZero() {           // Review Focus 2
        XCTAssertEqual(FinderFolder.nextCycleIndex(previous: 3, samePanel: true, step: 1, count: 0), 0)
    }
    func testFlagParserDefaultsAndRest() throws {
        let r = try FinderFolder.extractFlags(["--check", "my.conf"])
        XCTAssertEqual(r.flags, RuntimeFlags()); XCTAssertEqual(r.rest, ["--check", "my.conf"])
    }
    func testFlagParserDebugAndMethod() throws {
        let r = try FinderFolder.extractFlags(["--debug", "--jump-method=paste", "a.conf", "--debug"])
        XCTAssertTrue(r.flags.debug); XCTAssertEqual(r.flags.jumpMethod, .paste); XCTAssertEqual(r.rest, ["a.conf"])
    }
    func testFlagParserRejectsBadJumpMethod() {               // Review Focus 4
        for bad in ["--jump-method", "--jump-method=", "--jump-method=auto2", "--jump-method=AX"] {
            XCTAssertThrowsError(try FinderFolder.extractFlags([bad])) {
                XCTAssertEqual($0 as? FlagError, FlagError(message: "bad --jump-method value (ax|paste)"))
            }
        }
    }

}
