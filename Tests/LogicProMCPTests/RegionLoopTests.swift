import XCTest
@testable import LogicProMCP

final class RegionLoopTests: XCTestCase {
    func testReadsExactLength() {
        XCTAssertEqual(RegionLoop.length("15 bars "), .init(bars: 15, beats: 0))
        XCTAssertEqual(RegionLoop.length("1 bar "), .init(bars: 1, beats: 0))
        XCTAssertEqual(RegionLoop.length("14 bars 3 beats "), .init(bars: 14, beats: 3))
        XCTAssertNil(RegionLoop.length("14 bars 3 beats 2 divisions "))
        XCTAssertNil(RegionLoop.length(""))
    }

    func testCountsBeats() {
        XCTAssertEqual(RegionLoop.approximateBars("14 bars 3 beats "), 14.75)
        XCTAssertEqual(RegionLoop.approximateBars("2 beats "), 0.5)
        XCTAssertNil(RegionLoop.approximateBars(""))
    }

    func testReadsStartBar() {
        XCTAssertEqual(RegionLoop.startBar("Region starts at 17 bars  and ends at 19 bars , e minor"), 17)
        XCTAssertNil(RegionLoop.startBar("Region starts at 16 bars 3 beats  and ends at 17 bars "))
    }
}
