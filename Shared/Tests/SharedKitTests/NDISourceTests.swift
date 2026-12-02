import XCTest
@testable import SharedKit

final class NDISourceTests: XCTestCase {

    func testSplitsMachineAndSourceName() {
        let source = NDISource(name: "MY-MAC.LOCAL (Sendit)")
        XCTAssertEqual(source.machineName, "MY-MAC.LOCAL")
        XCTAssertEqual(source.sourceName, "Sendit")
        XCTAssertEqual(source.id, "MY-MAC.LOCAL (Sendit)")
    }

    func testKeepsParenthesesInsideSourceNames() {
        let source = NDISource(name: "STUDIO.LOCAL (Desk Mic (Left))")
        XCTAssertEqual(source.machineName, "STUDIO.LOCAL")
        XCTAssertEqual(source.sourceName, "Desk Mic (Left)")
    }

    func testFallsBackToFullNameWithoutParentheses() {
        let source = NDISource(name: "Unusual Name")
        XCTAssertEqual(source.machineName, "Unusual Name")
        XCTAssertEqual(source.sourceName, "Unusual Name")
    }
}
