import MCP
import XCTest
@testable import LogicProMCP

final class PluginAndStemTests: XCTestCase {
    func testReadoutsBecomeNumbers() {
        let cases: [(String, Double)] = [
            ("110 Hz", 110), ("+3.1 dB", 3.1), ("-1,5 dB", -1.5), ("0.71 ", 0.71), ("12 dB/Oct", 12),
            ("3.9:1", 3.9), ("1.2 kHz", 1200), ("81.0 ms", 81), ("1.0 s", 1000), ("-∞ dB", -.infinity),
        ]
        for (text, expected) in cases { XCTAssertEqual(PluginWindow.number(from: text), expected, text) }
        XCTAssertNil(PluginWindow.number(from: "Off"))
        XCTAssertNil(PluginWindow.number(from: ""))
    }

    func testSettingsKeepSwitchesAndNumbersApart() throws {
        let json = #"{"a": true, "b": 1, "c": "off", "d": "-3 dB", "e": "loud"}"#
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let parsed = object.compactMapValues(PluginWindow.Setting.parse)
        XCTAssertEqual(parsed, ["a": .toggle(true), "b": .number(1), "c": .toggle(false), "d": .number(-3)])
    }

    func testApproachFindsTheNearestPositionWithoutLeavingTheWay() {
        // Like Logic's release: 0...119 on a rising curve.
        for (target, expected) in [(120.0, 55.0), (81.0, 48.0), (5.0, 5.0), (9_999.0, 119.0)] {
            var at = 48.0
            var visited: [Double] = []
            let curve = { (p: Double) in p <= 48 ? 5 + (p - 5) * 76 / 43 : 81 + (p - 48) * 5.6 }
            let problem = PluginWindow.approach(
                target, name: "Release", range: 0...119,
                position: { at }, shown: { curve(at) }, move: { at = $0; visited.append($0); return true }
            )
            XCTAssertNil(problem)
            XCTAssertEqual(at, expected)
            XCTAssertLessThan(visited.count, 25)
        }
    }

    func testSetPluginRejectsMissingSettings() async {
        let result = await MixerDispatcher.handle(
            command: "set_plugin", params: ["track": .int(1), "plugin": .string("Channel EQ")],
            router: ChannelRouter(), cache: StateCache()
        )
        XCTAssertEqual(result.isError, true)
    }

    private func sine(_ hz: Double, _ amplitude: Double, seconds: Double = 2) -> [Float] {
        (0..<Int(48_000 * seconds)).map { Float(amplitude * sin(2 * .pi * hz * Double($0) / 48_000)) }
    }

    func testASineLandsInItsBandAtItsLevel() throws {
        let tone = sine(1000, 0.5)
        let stem = try XCTUnwrap(StemAnalysis.measure(name: "x", left: tone, right: tone, rate: 48_000))
        // 0.5 peak is -6.02 dBFS, so -9.03 dB RMS.
        XCTAssertEqual(stem.levels[4], -9.03, accuracy: 0.1)
        XCTAssertEqual(stem.peak, -6.02, accuracy: 0.05)
        XCTAssertEqual(stem.balance, 0, accuracy: 0.01)
        XCTAssertLessThan(stem.levels[1], -60)
    }

    func testClashesAreOnlyTracksNearTheLoudest() throws {
        let stems = try [("kick", 50.0, 0.5), ("bass", 45.0, 0.4), ("pad", 50.0, 0.1), ("lead", 1000.0, 0.5)].map {
            try XCTUnwrap(StemAnalysis.measure(name: $0.0, left: sine($0.1, $0.2), right: sine($0.1, $0.2), rate: 48_000))
        }
        let clashes = StemAnalysis.clashes(stems)
        XCTAssertEqual(clashes.map(\.band), [0])
        XCTAssertEqual(clashes.first?.stems.map(\.name), ["kick", "bass"])
    }

    func testSectionTimesIncludeTheLeadIn() throws {
        guard case .success(let request) = StemAnalysis.Request.parse([
            "folder": .string("/tmp"), "start_bar": .int(17), "end_bar": .int(23), "tempo": .int(120),
            "lead_in_beats": .int(2),
        ]) else { return XCTFail("rejected") }
        XCTAssertEqual(request.startSeconds, 33)
        XCTAssertEqual(request.seconds, 12)
    }
}
