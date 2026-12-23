import Foundation
import MCP

struct TransportDispatcher {
    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache
    ) async -> CallTool.Result {
        switch command {
        case "play":
            let result = await router.route(operation: "transport.play")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "stop":
            let result = await router.route(operation: "transport.stop")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "record":
            let result = await router.route(operation: "transport.record")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "pause":
            let result = await router.route(operation: "transport.pause")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "rewind":
            let result = await router.route(operation: "transport.rewind")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "fast_forward":
            let result = await router.route(operation: "transport.fast_forward")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "toggle_cycle":
            let result = await router.route(operation: "transport.toggle_cycle")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "toggle_metronome":
            let result = await router.route(operation: "transport.toggle_metronome")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "toggle_count_in":
            let result = await router.route(operation: "transport.toggle_count_in")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "set_tempo":
            let tempo: Double
            switch InputValidation.double(
                params,
                keys: ["tempo", "bpm"],
                default: 120,
                range: 20...999,
                label: "tempo"
            ) {
            case .success(let value): tempo = value
            case .failure(let message):
                return CallTool.Result(content: [.text(message)], isError: true)
            }
            let result = await router.route(
                operation: "transport.set_tempo",
                params: ["bpm": String(tempo)]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "goto_position":
            if params["bar"] != nil {
                let bar: Int
                switch InputValidation.int(params, keys: ["bar"], range: 1...999_999, label: "bar") {
                case .success(let value): bar = value
                case .failure(let message):
                    return CallTool.Result(content: [.text(message)], isError: true)
                }
                let result = await router.route(
                    operation: "transport.goto_position",
                    params: ["position": "\(bar).1.1.1"]
                )
                return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)
            }
            let time = params["time"]?.stringValue
                ?? params["position"]?.stringValue
                ?? "1.1.1.1"
            guard Self.isSafePosition(time) else {
                return CallTool.Result(
                    content: [.text("time/position must use digits separated by ':' or '.'")],
                    isError: true
                )
            }
            if time.contains(":") {
                return CallTool.Result(content: [.text("Give a position in bars, like \"17\" or \"17.3.1.1\". For SMPTE time use logic_midi's mmc_locate.")], isError: true)
            }
            let result = await router.route(
                operation: "transport.goto_position",
                params: ["position": time]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "launch_scene", "launch_cell", "stop_cells":
            var routed: [String: String] = [:]
            for key in ["scene", "track"] where command == "launch_cell" || (command == "launch_scene" && key == "scene") {
                switch InputValidation.int(params, keys: [key], range: (key == "scene" ? 1 : 0)...9999, label: key) {
                case .success(let value): routed[key] = String(value)
                case .failure(let message): return CallTool.Result(content: [.text(message)], isError: true)
                }
            }
            let result = await router.route(operation: command == "stop_cells" ? "cells.stop" : "cells.launch", params: routed)
            if command == "launch_cell", result.isSuccess {
                // While Logic is stopped, a cell only waits for playback. A scene starts it by itself.
                let play = await router.route(operation: "transport.play")
                return CallTool.Result(content: [.text(result.message + ". " + play.message)], isError: !play.isSuccess)
            }
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        default:
            return CallTool.Result(
                content: [.text("Unknown transport command: \(command). Available: play, stop, record, pause, rewind, fast_forward, toggle_cycle, toggle_metronome, set_tempo, goto_position, toggle_count_in, launch_scene, launch_cell, stop_cells")],
                isError: true
            )
        }
    }

    static func isSafePosition(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 32 else { return false }
        guard value.contains(":") != value.contains(".") else { return false }
        let separator: Character = value.contains(":") ? ":" : "."
        let fields = value.split(separator: separator, omittingEmptySubsequences: false)
        return fields.count == 4 && fields.allSatisfy {
            !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber }
        }
    }
}
