import Foundation
import MCP

struct EditDispatcher {
    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache
    ) async -> CallTool.Result {
        switch command {
        case "undo":
            let result = await router.route(operation: "edit.undo")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "redo":
            let result = await router.route(operation: "edit.redo")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "cut":
            let result = await router.route(operation: "edit.cut")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "copy":
            let result = await router.route(operation: "edit.copy")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "paste":
            let result = await router.route(operation: "edit.paste")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "delete":
            let result = await router.route(operation: "edit.delete")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "select_all":
            let result = await router.route(operation: "edit.select_all")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "split":
            let result = await router.route(operation: "edit.split")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "join":
            let result = await router.route(operation: "edit.join")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "quantize":
            let value = params["value"]?.stringValue ?? "1/16"
            let result = await router.route(
                operation: "edit.quantize",
                params: ["value": value]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "bounce_in_place":
            let result = await router.route(operation: "edit.bounce_in_place")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "set_loop_end":
            var routed: [String: String] = [:]
            switch InputValidation.string(params, keys: ["name"], maxLength: 200, label: "name") {
            case .success(let parsed): routed["name"] = parsed
            case .failure(let message): return CallTool.Result(content: [.text(message)], isError: true)
            }
            for key in ["end_bar", "end_beat", "start_bar"] where key == "end_bar" || params[key] != nil {
                switch InputValidation.int(params, keys: [key], range: 1...9999, label: key) {
                case .success(let parsed): routed[key] = String(parsed)
                case .failure(let message): return CallTool.Result(content: [.text(message)], isError: true)
                }
            }
            let result = await router.route(operation: "region.set_loop_end", params: routed)
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "import_audio":
            func refuse(_ message: String) -> CallTool.Result { CallTool.Result(content: [.text(message)], isError: true) }
            let track: Int, bar: Int
            switch InputValidation.int(params, keys: ["track"], range: 0...999_999, label: "track") {
            case .success(let parsed): track = parsed
            case .failure(let message): return refuse(message)
            }
            switch InputValidation.int(params, keys: ["bar"], range: 1...9999, label: "bar") {
            case .success(let parsed): bar = parsed
            case .failure(let message): return refuse(message)
            }
            guard let path = params["path"]?.stringValue, path.hasPrefix("/"), FileManager.default.isReadableFile(atPath: path),
                  ["wav", "aif", "aiff", "caf", "mp3", "m4a", "flac"].contains((path as NSString).pathExtension.lowercased()) else {
                return refuse("path must be the full path of an audio file")
            }
            let selected = await router.selectTrack(track)
            guard selected.isSuccess else { return refuse(selected.message) }
            let moved = await router.route(operation: "transport.goto_position", params: ["position": "\(bar).1.1.1"])
            guard moved.isSuccess else { return refuse(moved.message) }
            var routed = ["path": path, "track": String(track), "bar": String(bar)]
            // The state is read in the background and is empty for the first seconds.
            for _ in 0..<50 where routed["tempo"] == nil {
                let transport = await cache.getTransport()
                if let tempo = transport.tempo, let beats = transport.timeSignature?.split(separator: "/"), beats.last == "4" {
                    routed["tempo"] = String(tempo)
                    routed["beats_per_bar"] = String(beats[0])
                } else { try? await Task.sleep(for: .milliseconds(100)) }
            }
            let result = await router.route(operation: "region.import_audio", params: routed)
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "select_region", "delete_region", "export_region", "add_cell", "warp":
            func refuse(_ message: String) -> CallTool.Result { CallTool.Result(content: [.text(message)], isError: true) }
            let target = EventEditor.RegionTarget(
                name: params["region"]?.stringValue, track: params["track"]?.intValue, position: MIDIDispatcher.position(params["region_start"])
            )
            guard target != EventEditor.RegionTarget(), params["region_start"] == nil || target.position != nil else {
                return refuse("Give region (its name), track or region_start")
            }
            let folder = ((params["folder"]?.stringValue ?? "") as NSString).expandingTildeInPath
            if command == "export_region" {
                var isDirectory = ObjCBool(false)
                guard folder.hasPrefix("/"), FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else {
                    return refuse("folder must be the full path of an existing, empty folder")
                }
            }
            let json: Data?
            if command == "warp" {
                let request = FlexTime.Request(
                    region: target, mode: params["mode"]?.stringValue, quantize: params["quantize"]?.stringValue,
                    followTempo: params["follow_tempo"]?.boolValue, fitToBar: params["fit_to_bar"]?.boolValue
                )
                guard request.mode != nil || request.quantize != nil || request.fitToBar == true else {
                    return refuse("warp needs mode, quantize or fit_to_bar")
                }
                guard request.mode?.lowercased() != "off" || request.quantize == nil else { return refuse("Quantize needs Flex, so mode can't be off") }
                json = try? JSONEncoder().encode(request)
            } else { json = try? JSONEncoder().encode(target) }
            guard let json else { return refuse("Could not encode the request") }
            let result = await router.route(
                operation: ["warp": "region.warp", "delete_region": "region.delete_one", "export_region": "region.export", "add_cell": "cells.add"][command] ?? "region.select_one", params: [
                    "request": String(decoding: json, as: UTF8.self), "with_automation": params["with_automation"]?.boolValue == true ? "true" : "false",
                    "folder": folder,
                ]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "duplicate":
            let result = await router.route(operation: "edit.select_all")
            guard result.isSuccess else {
                return CallTool.Result(content: [.text(result.message)], isError: true)
            }
            let copyResult = await router.route(operation: "edit.copy")
            guard copyResult.isSuccess else {
                return CallTool.Result(content: [.text(copyResult.message)], isError: true)
            }
            let pasteResult = await router.route(operation: "edit.paste")
            return CallTool.Result(content: [.text(pasteResult.message)], isError: !pasteResult.isSuccess)

        case "scene_to_tracks":
            var routed: [String: String] = [:]
            for key in ["scene", "bar"] {
                switch InputValidation.int(params, keys: [key], range: 1...9999, label: key) {
                case .success(let value): routed[key] = String(value)
                case .failure(let message): return CallTool.Result(content: [.text(message)], isError: true)
                }
            }
            let moved = await router.route(operation: "transport.goto_position", params: ["position": "\(routed["bar"]!).1.1.1"])
            guard moved.isSuccess else { return CallTool.Result(content: [.text(moved.message)], isError: true) }
            let result = await router.route(operation: "cells.place", params: routed)
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "list_cells", "delete_cell":
            var routed: [String: String] = [:]
            for key in ["scene", "track"] where command == "delete_cell" {
                switch InputValidation.int(params, keys: [key], range: (key == "scene" ? 1 : 0)...9999, label: key) {
                case .success(let value): routed[key] = String(value)
                case .failure(let message): return CallTool.Result(content: [.text(message)], isError: true)
                }
            }
            let result = await router.route(operation: command == "list_cells" ? "cells.list" : "cells.delete", params: routed)
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        default:
            return CallTool.Result(
                content: [.text("Unknown edit command: \(command). Available: undo, redo, cut, copy, paste, delete, select_all, split, join, quantize, bounce_in_place, set_loop_end, import_audio, select_region, delete_region, export_region, warp, duplicate, list_cells, add_cell, delete_cell, scene_to_tracks")],
                isError: true
            )
        }
    }
}
