import Foundation
import MCP

struct MixerDispatcher {
    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache
    ) async -> CallTool.Result {
        switch command {
        case "set_volume":
            let track: Int
            switch InputValidation.int(params, keys: ["track", "index"], range: 0...999_999, label: "track") {
            case .success(let parsed): track = parsed
            case .failure(let message): return error(message)
            }
            let level: [String: String]
            switch levelParams(params) {
            case .success(let parsed): level = parsed
            case .failure(let message): return error(message)
            }
            let result = await router.route(
                operation: "mixer.set_volume",
                params: level.merging(["track": String(track)]) { $1 }
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "set_pan":
            let track: Int
            let value: Double
            switch InputValidation.int(params, keys: ["track", "index"], range: 0...999_999, label: "track") {
            case .success(let parsed): track = parsed
            case .failure(let message): return error(message)
            }
            switch InputValidation.double(params, keys: ["value", "pan"], range: -1...1, label: "value") {
            case .success(let parsed): value = parsed
            case .failure(let message): return error(message)
            }
            let result = await router.route(
                operation: "mixer.set_pan",
                params: ["track": String(track), "value": String(value)]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "set_master_volume":
            let level: [String: String]
            switch levelParams(params) {
            case .success(let parsed): level = parsed
            case .failure(let message): return error(message)
            }
            let result = await router.route(operation: "mixer.set_master_volume", params: level)
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "get_plugin", "set_plugin":
            var routed: [String: String] = [:]
            switch InputValidation.int(params, keys: ["track", "index"], range: 0...999_999, label: "track") {
            case .success(let parsed): routed["track"] = String(parsed)
            case .failure(let message): return error(message)
            }
            switch InputValidation.string(params, keys: ["plugin"], maxLength: 100, label: "plugin") {
            case .success(let parsed): routed["plugin"] = parsed
            case .failure(let message): return error(message)
            }
            if params["slot"] != nil {
                switch InputValidation.int(params, keys: ["slot"], range: 1...15, label: "slot") {
                case .success(let parsed): routed["slot"] = String(parsed)
                case .failure(let message): return error(message)
                }
            }
            if command == "get_plugin", params["search"] != nil {
                switch InputValidation.string(params, keys: ["search"], maxLength: 100, label: "search") {
                case .success(let parsed): routed["search"] = parsed
                case .failure(let message): return error(message)
                }
            }
            if command == "set_plugin" {
                if params["side_chain"] != nil {
                    switch InputValidation.string(params, keys: ["side_chain"], maxLength: 100, label: "side_chain") {
                    case .success(let parsed): routed["side_chain"] = parsed
                    case .failure(let message): return error(message)
                    }
                }
                if let bypass = params["bypass"] {
                    guard let value = bypass.boolValue else { return error("bypass must be true or false") }
                    routed["bypass"] = String(value)
                }
                if params["settings"] != nil || (routed["side_chain"] == nil && routed["bypass"] == nil) {
                    guard let settings = params["settings"]?.objectValue, !settings.isEmpty,
                          let data = try? JSONEncoder().encode(settings) else {
                        return error("settings must be an object of parameter names and values")
                    }
                    routed["settings"] = String(decoding: data, as: UTF8.self)
                }
            }
            let result = await router.route(operation: "mixer.\(command)", params: routed)
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "get_parameters", "set_parameter":
            var routed: [String: String] = [:]
            let track: Int
            switch InputValidation.int(params, keys: ["track", "index"], range: 0...999_999, label: "track") {
            case .success(let parsed): track = parsed
            case .failure(let message): return error(message)
            }
            var numbers = [("slot", 1...9)]
            if command == "get_parameters" {
                numbers += [("first", 1...9999), ("count", 1...600)]
            } else {
                numbers.append(("parameter", 1...9999))
                guard params["parameter"] != nil else { return error("parameter is required") }
                guard (params["position"] == nil) != (params["value"] == nil) else {
                    return error("Give either position (0-1) or value (the number Logic should show)")
                }
            }
            for (key, range) in numbers where params[key] != nil {
                switch InputValidation.int(params, keys: [key], range: range, label: key) {
                case .success(let parsed): routed[key] = String(parsed)
                case .failure(let message): return error(message)
                }
            }
            for (key, range) in [("position", 0.0...1.0), ("value", -1_000_000.0...1_000_000.0)] where params[key] != nil {
                switch InputValidation.double(params, keys: [key], range: range, label: key) {
                case .success(let parsed): routed[key] = String(parsed)
                case .failure(let message): return error(message)
                }
            }
            for key in command == "set_parameter" ? ["name"] : ["search"] where key == "name" || params[key] != nil {
                switch InputValidation.string(params, keys: [key], maxLength: 100, label: key) {
                case .success(let parsed): routed[key] = parsed
                case .failure(let message): return error(message)
                }
            }
            let selected = await router.selectTrack(track)
            guard selected.isSuccess else { return error(selected.message) }
            let result = await router.route(operation: "surface.\(command)", params: routed)
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "set_insert", "set_send", "set_output":
            var routed: [String: String] = [:]
            let track: Int
            switch InputValidation.int(params, keys: ["track", "index"], range: 0...999_999, label: "track") {
            case .success(let parsed): track = parsed
            case .failure(let message): return error(message)
            }
            if command != "set_output" {
                switch InputValidation.int(params, keys: ["slot"], range: 1...9, label: "slot") {
                case .success(let parsed): routed["slot"] = String(parsed)
                case .failure(let message): return error(message)
                }
            }
            let name = command == "set_insert" ? "plugin" : "to"
            if command != "set_send" || params["to"] != nil {
                switch InputValidation.string(params, keys: [name], maxLength: 100, label: name) {
                case .success(let parsed): routed[name] = parsed
                case .failure(let message): return error(message)
                }
            }
            if command == "set_send", params["db"] != nil {
                switch InputValidation.double(params, keys: ["db"], range: decibelRange, label: "db") {
                case .success(let parsed): routed["db"] = String(parsed)
                case .failure(let message): return error(message)
                }
            }
            if command == "set_send", routed["to"] == nil, routed["db"] == nil { return error("set_send needs to, db or both") }
            let selected = await router.selectTrack(track)
            guard selected.isSuccess else { return error(selected.message) }
            let result = await router.route(operation: "surface.\(command)", params: routed)
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "get_levels":
            let first: Int, seconds: Double
            switch InputValidation.int(params, keys: ["first_track"], default: 0, range: 0...999, label: "first_track") {
            case .success(let value): first = value
            case .failure(let message): return error(message)
            }
            switch InputValidation.double(params, keys: ["seconds"], default: 2, range: 0.5...30, label: "seconds") {
            case .success(let value): seconds = value
            case .failure(let message): return error(message)
            }
            let result = await router.route(operation: "surface.levels", params: ["first_track": String(first), "seconds": String(seconds)])
            guard result.isSuccess, let peaks = try? JSONDecoder().decode([Int].self, from: Data(result.message.utf8)) else { return error(result.message) }
            let tracks = await cache.getTracks()
            let lines = peaks.enumerated().map { offset, peak in
                let name = tracks.first { $0.id == first + offset }.map { "\"\($0.name)\"" } ?? "another channel or nothing"
                return "\(first + offset)  \(name)  \(peak)" + (peak == 0 ? " (silent)" : peak == 14 ? " (clipping)" : "")
            }
            return CallTool.Result(content: [.text(lines.joined(separator: "\n"))], isError: false)

        case "analyze_stems":
            switch StemAnalysis.Request.parse(params) {
            case .failure(let message): return error(message)
            case .success(let request):
                switch StemAnalysis.run(request) {
                case .success(let report): return CallTool.Result(content: [.text(report)], isError: false)
                case .failure(let message): return error(message)
                }
            }

        default:
            return CallTool.Result(
                content: [.text("Unknown mixer command: \(command). Available: set_volume, set_pan, set_master_volume, get_plugin, set_plugin, get_parameters, set_parameter, set_insert, set_send, set_output, get_levels, analyze_stems")],
                isError: true
            )
        }
    }

    /// Logic's fader tops out at +6 dB; below about -144 dB it reads -inf.
    static let decibelRange: ClosedRange<Double> = -144...6

    /// A volume as `db` (Logic's own dB readout) or `value` (0-1 of the fader's travel).
    private static func levelParams(_ params: [String: Value]) -> Validation<[String: String]> {
        if params["db"] != nil {
            switch InputValidation.double(params, keys: ["db"], range: decibelRange, label: "db") {
            case .success(let db): return .success(["db": String(db)])
            case .failure(let message): return .failure(message)
            }
        }
        switch InputValidation.double(params, keys: ["value", "volume"], range: 0...1, label: "value") {
        case .success(let value): return .success(["value": String(value)])
        case .failure(let message): return .failure(message)
        }
    }

    private static func error(_ message: String) -> CallTool.Result {
        CallTool.Result(content: [.text(message)], isError: true)
    }
}
