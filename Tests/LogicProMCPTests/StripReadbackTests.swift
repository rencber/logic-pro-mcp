import XCTest
@testable import LogicProMCP

/// Control names measured in Logic Pro 13's channel strips.
final class StripReadbackTests: XCTestCase {
    func testTypeFromStripControls() {
        XCTAssertEqual(AXValueExtractors.stripType(descriptions: ["record", "channel mode", "input"], headerIsRecordable: true), .audio)
        XCTAssertEqual(AXValueExtractors.stripType(descriptions: ["MIDI plug-in", "input"], headerIsRecordable: true), .softwareInstrument)
        XCTAssertEqual(AXValueExtractors.stripType(descriptions: ["bounce", "channel mode"], headerIsRecordable: false), .master)
        XCTAssertNil(AXValueExtractors.stripType(descriptions: ["channel mode", "input"], headerIsRecordable: false))
    }

    func testHeaderPanIsCenteredAt64() {
        XCTAssertEqual(MixerScale.normalizedHeaderPan(position: 0), -1)
        XCTAssertEqual(MixerScale.normalizedHeaderPan(position: 64), 0)
        XCTAssertEqual(MixerScale.normalizedHeaderPan(position: 127), 1)
    }
}
