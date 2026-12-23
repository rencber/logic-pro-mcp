import MCP
import XCTest
@testable import LogicProMCP

final class NotesAndAutomationTests: XCTestCase {
    func testPositionsBecomeBeats() {
        XCTAssertEqual(MackieChannel.beats([1, 1, 1, 1], beatsPerBar: 4), 0)
        XCTAssertEqual(MackieChannel.beats([17, 1, 1, 1], beatsPerBar: 4), 64)
        XCTAssertEqual(MackieChannel.beats([1, 2, 3, 121], beatsPerBar: 4), 1.625)
        XCTAssertEqual(MackieChannel.beats([3, 1, 1, 1], beatsPerBar: 3), 6)
    }

    func testCurveGoesInLinesAndJumps() {
        let points = [(beat: 0.0, value: 0.0), (beat: 4.0, value: 1.0), (beat: 4.0, value: 0.2), (beat: 8.0, value: 0.6)]
        XCTAssertEqual(MackieChannel.value(at: 2, of: points), 0.5)
        XCTAssertEqual(MackieChannel.value(at: 4, of: points), 0.2)
        XCTAssertEqual(MackieChannel.value(at: 6, of: points), 0.4, accuracy: 0.0001)
        XCTAssertEqual(MackieChannel.value(at: 99, of: points), 0.6)
    }

    func testShortPositionsAreFilledIn() {
        XCTAssertEqual(EventList.segments("17", fill: 1), [17, 1, 1, 1])
        XCTAssertEqual(EventList.segments("0.0.2", fill: 0), [0, 0, 2, 0])
        XCTAssertNil(EventList.segments("17.0", fill: 1))
        XCTAssertNil(EventList.segments("a", fill: 1))
        XCTAssertNil(EventList.segments("1.1.1.1.1", fill: 1))
        XCTAssertTrue(EventEditor.isOrdered("9", "10"))
        XCTAssertTrue(EventEditor.isOrdered("10", "10.1.1.1"))
        XCTAssertFalse(EventEditor.isOrdered("10.2", "10"))
    }

    func testRegionBars() {
        func bars(_ position: String, _ length: String) -> Range<Int>? {
            EventEditor.bars(.init(name: "A", track: "1", position: position, length: length))
        }
        XCTAssertEqual(bars("5.1.1.1", "8.0.0.0"), 5..<13)
        XCTAssertEqual(bars("5.1.1.1", "0.1.0.0"), 5..<6)
        XCTAssertEqual(bars("5.3.1.1", "1.0.0.0"), 5..<7)
    }

    func testPlaybackChatterIsNoAnswer() {
        XCTAssertTrue(MackieState.isAnswer([0xF0, 0x00]))
        XCTAssertTrue(MackieState.isAnswer([0x90, 0x5E, 0x7F]))
        XCTAssertTrue(MackieState.isAnswer([0xB0, 0x4A, 0x31]))
        XCTAssertFalse(MackieState.isAnswer([0xB0, 0x42, 0x31]))
        XCTAssertFalse(MackieState.isAnswer([0xD0, 0x15]))
        XCTAssertFalse(MackieState.isAnswer([0x90, 0x10, 0x7F]))
    }

    private func curve(_ params: [String: Value]) -> [String: String]? {
        if case .success(let routed) = TrackDispatcher.automationCurve(params) { return routed }
        return nil
    }

    private func points(_ pairs: [(String, Double)]) -> Value {
        .array(pairs.map { .object(["position": .string($0.0), "value": .double($0.1)]) })
    }

    func testAutomationRequests() {
        let good = points([("17", 0.2), ("18.3", 0.8)])
        XCTAssertEqual(curve(["name": .string("volume"), "points": good])?["name"], "Volume")
        let plugin = curve(["name": .string("Cutoff"), "parameter": .int(9), "slot": .int(2), "points": good])
        XCTAssertEqual(plugin?["parameter"], "9")
        XCTAssertEqual(plugin?["slot"], "2")
        XCTAssertNil(curve(["name": .string("Cutoff"), "points": good]))
        XCTAssertNil(curve(["points": good]))
        XCTAssertNil(curve(["name": .string("Pan"), "points": points([("17", 0.2)])]))
        XCTAssertNil(curve(["name": .string("Pan"), "points": points([("18", 0.2), ("17", 0.2)])]))
        XCTAssertNil(curve(["name": .string("Pan"), "points": points([("17", 0.2), ("18", 1.2)])]))
    }

    func testDeletingAutomationNeedsAPlaceAndARange() {
        func range(_ on: Value, _ from: String, _ to: String) -> EventEditor.AutomationRequest? {
            let params: [String: Value] = ["name": .string("Volume"), "on": on, "from": .string(from), "to": .string(to)]
            if case .success(let request) = TrackDispatcher.automationRange(params) { return request }
            return nil
        }
        XCTAssertEqual(range(.string("strip"), "1", "9")?.channel, 1)
        XCTAssertEqual(range(.string("instrument"), "1", "9")?.channel, 2)
        XCTAssertEqual(range(.int(1), "1", "9")?.channel, 3)
        XCTAssertNil(range(.string("master"), "1", "9"))
        XCTAssertNil(range(.string("strip"), "9", "1"))
    }

    func testWriteNotesOnlyMovesToAValidTrack() async {
        let router = ChannelRouter()
        let result = await MIDIDispatcher.handle(
            command: "write_notes",
            params: ["bar": .int(1), "track": .int(-1), "notes": .array([.object(["pitch": .int(60), "start": .int(0), "length": .int(1)])])],
            router: router, cache: StateCache()
        )
        XCTAssertEqual(result.isError, true)
    }

    func testMovingAPositionByTicksCarriesOver() {
        XCTAssertEqual(MackieChannel.shift([17, 1, 1, 1], by: -1, beatsPerBar: 4), [16, 4, 4, 240])
        XCTAssertEqual(MackieChannel.shift([16, 4, 4, 240], by: 1, beatsPerBar: 4), [17, 1, 1, 1])
        XCTAssertEqual(MackieChannel.shift([5, 1, 1, 1], by: -1, beatsPerBar: 3), [4, 3, 4, 240])
        XCTAssertEqual(MackieChannel.shift([1, 1, 1, 1], by: -1, beatsPerBar: 4), [1, 1, 1, 1])
    }

    func testAutomationPositionsBelongToOneParameterInOnePlace() {
        let text = """
        Automation on track 1:
        1.1.1.1  instrument  Cutoff = 38
        2.1.1.1  slot 1  Cutoff = 20
        3.1.1.1  instrument  Cutoff 2 = 20
        4.1.1.1  instrument  cutoff = 50
        """
        XCTAssertEqual(TrackDispatcher.automationPositions(text, place: "instrument", name: "Cutoff"), ["1.1.1.1", "4.1.1.1"])
    }

    func testFlexTitlesFitWhatLogicShows() {
        XCTAssertTrue(FlexTime.isGrid("1/4 Note", "1/4"))
        XCTAssertTrue(FlexTime.isGrid("1/8 Triplet (1/12)", "1/8 triplet"))
        XCTAssertFalse(FlexTime.isGrid("1/16 Note", "1/1"))
        XCTAssertTrue(FlexTime.isMode("Flex Time - Slicing", "slicing"))
        XCTAssertTrue(FlexTime.isMode("Flex Time - Speed (FX)", "Speed"))
        XCTAssertFalse(FlexTime.isMode("Flex Time - Rhythmic", "Off"))
    }

    func testRegionCommandsRefuseIncompleteRequests() async {
        let requests: [(String, [String: Value])] = [
            ("warp", ["region": .string("Drums")]), ("warp", ["quantize": .string("1/4")]),
            ("warp", ["region": .string("Drums"), "mode": .string("off"), "quantize": .string("1/4")]),
            ("delete_region", [:]), ("export_region", ["region": .string("Drums"), "folder": .string("/no/such/folder")]),
            ("delete_cell", ["scene": .int(1)]), ("scene_to_tracks", ["scene": .int(0), "bar": .int(1)]),
        ]
        for (command, params) in requests {
            let result = await EditDispatcher.handle(command: command, params: params, router: ChannelRouter(), cache: StateCache())
            XCTAssertEqual(result.isError, true, command)
        }
    }

    func testLiveLoopsCellsCountTracksFromZero() {
        XCTAssertEqual(LiveLoops.place("scene 12 track 3")?.scene, 12)
        XCTAssertEqual(LiveLoops.place("scene 12 track 3")?.track, 2)
        XCTAssertNil(LiveLoops.place("scene 12")?.scene)
        XCTAssertTrue(LiveLoops.Cell(scene: 1, track: 0, name: "", state: "empty, selected").isEmpty)
        XCTAssertTrue(LiveLoops.Cell(scene: 1, track: 0, name: "Bass", state: "Looping, Start/Stop, Queued").isQueued)
    }

    func testMetersKeepTheHighestLevel() {
        var state = MackieState()
        for byte: UInt8 in [0x25, 0x2C, 0x23, 0x2F, 0x7E] { state.apply([0xD0, byte]) }
        XCTAssertEqual(state.peaks, [0, 0, 12, 0, 0, 0, 0, 14])
        state.forgetPeaks()
        XCTAssertEqual(state.peaks, [Int](repeating: 0, count: 8))
    }
}
