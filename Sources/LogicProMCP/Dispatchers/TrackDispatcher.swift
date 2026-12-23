import Foundation
import MCP

struct TrackDispatcher {
    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache
    ) async -> CallTool.Result {
        switch command {
        case "select":
            if let index = params["index"]?.intValue {
                let result = await router.route(
                    operation: "track.select",
                    params: ["index": String(index)]
                )
                return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)
            }
            if let name = params["name"]?.stringValue {
                // Find track by name in cache
                let tracks = await cache.getTracks()
                if let track = tracks.first(where: { $0.name.localizedCaseInsensitiveContains(name) }) {
                    let result = await router.route(
                        operation: "track.select",
                        params: ["index": String(track.id)]
                    )
                    return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)
                }
                return CallTool.Result(content: [.text("No track found matching '\(name)'")], isError: true)
            }
            return CallTool.Result(content: [.text("select requires 'index' or 'name' param")], isError: true)

        case "create_audio":
            let result = await router.route(operation: "track.create_audio")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "create_instrument":
            let result = await router.route(operation: "track.create_instrument")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "create_drummer":
            let result = await router.route(operation: "track.create_drummer")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "delete":
            let index: Int
            if params["index"] != nil {
                switch InputValidation.int(params, keys: ["index"], range: 0...999_999, label: "index") {
                case .success(let parsed): index = parsed
                case .failure(let message): return error(message)
                }
            } else {
                let selected = await router.route(operation: "track.get_selected")
                guard let track = try? JSONDecoder().decode(TrackState.self, from: Data(selected.message.utf8)) else {
                    return error("Could not tell which track is selected, so nothing was deleted: \(selected.message)")
                }
                index = track.id
            }
            let result = await router.route(operation: "track.delete", params: [
                "index": String(index), "with_regions": params["with_regions"]?.boolValue == true ? "true" : "false",
            ])
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "duplicate":
            if let index = params["index"]?.intValue {
                let selectResult = await router.route(
                    operation: "track.select",
                    params: ["index": String(index)]
                )
                guard selectResult.isSuccess else {
                    return CallTool.Result(content: [.text(selectResult.message)], isError: true)
                }
            }
            let result = await router.route(operation: "track.duplicate")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "rename":
            let index = params["index"]?.intValue ?? 0
            let name = params["name"]?.stringValue ?? ""
            let oldName = await cache.getTrack(at: index)?.name
            let result = await router.route(
                operation: "track.rename",
                params: ["index": String(index), "name": name]
            )
            if result.isSuccess {
                if let oldName { await cache.renameAssignedColor(from: oldName, to: name) }
                await cache.updateTrack(at: index) { $0.name = name }
            }
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "mute":
            let index = params["index"]?.intValue ?? 0
            let enabled = params["enabled"]?.boolValue ?? true
            let result = await router.route(
                operation: "track.set_mute",
                params: ["index": String(index), "muted": String(enabled)]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "solo":
            let index = params["index"]?.intValue ?? 0
            let enabled = params["enabled"]?.boolValue ?? true
            let result = await router.route(
                operation: "track.set_solo",
                params: ["index": String(index), "soloed": String(enabled)]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "arm":
            let index = params["index"]?.intValue ?? 0
            let enabled = params["enabled"]?.boolValue ?? true
            let result = await router.route(
                operation: "track.set_arm",
                params: ["index": String(index), "armed": String(enabled)]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "set_color":
            let color: Int
            switch InputValidation.int(params, keys: ["color"], range: colorRange, label: "color") {
            case .success(let parsed): color = parsed
            case .failure(let message): return error(message)
            }
            let targets: [String: String]
            switch targetParams(params) {
            case .success(let parsed): targets = parsed
            case .failure(let message): return error(message)
            }
            let result = await router.route(
                operation: "track.set_color",
                params: targets.merging(["color": String(color)]) { $1 }
            )
            if result.isSuccess {
                await recordColor(color, rows: coloredRows(result.message), router: router, cache: cache)
            }
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "read_automation", "write_automation", "delete_automation":
            let index: Int
            switch InputValidation.int(params, keys: ["index", "track"], range: 0...999_999, label: "index") {
            case .success(let parsed): index = parsed
            case .failure(let message): return error(message)
            }
            var routed: [String: String] = [:]
            if command == "write_automation" {
                switch automationCurve(params) {
                case .success(let parsed): routed = parsed
                case .failure(let message): return error(message)
                }
                // The state is read in the background and is empty for the first seconds.
                var transport = await cache.getTransport()
                for _ in 0..<50 where transport.tempo == nil || transport.timeSignature == nil {
                    try? await Task.sleep(for: .milliseconds(100))
                    transport = await cache.getTransport()
                }
                let signature = transport.timeSignature ?? "unknown"
                guard let tempo = transport.tempo, tempo > 0, signature.hasSuffix("/4"),
                      let beats = signature.split(separator: "/").first.flatMap({ Int($0) }) else {
                    return error("write_automation needs a known tempo and a time signature in quarters; Logic shows \(transport.tempo.map { "\($0)" } ?? "no tempo") and \(signature)")
                }
                routed["tempo"] = String(tempo)
                routed["beats_per_bar"] = String(beats)
            }
            if command == "delete_automation" {
                switch automationRange(params) {
                case .success(let request):
                    guard let json = try? JSONEncoder().encode(request) else { return error("Could not encode the request") }
                    routed["request"] = String(decoding: json, as: UTF8.self)
                case .failure(let message): return error(message)
                }
            }
            let selected = await router.selectTrack(index)
            guard selected.isSuccess else { return error(selected.message) }
            if command == "write_automation", params["play"]?.boolValue != true {
                return await drawAutomation(routed, router: router)
            }
            let operation = ["read_automation": "read_points", "write_automation": "write_points", "delete_automation": "delete_points"][command] ?? ""
            let result = await router.route(operation: "automation.\(operation)", params: routed)
            guard command == "write_automation", result.isSuccess else {
                return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)
            }
            let written = await router.route(operation: "automation.read_points")
            return CallTool.Result(content: [.text(result.message + ".\nRead back from Logic, "
                + (written.isSuccess ? automationSummary(written.message, name: routed["name"] ?? "") : "failed: " + written.message))], isError: false)

        case "set_automation":
            let index: Int
            switch InputValidation.int(params, keys: ["index", "track"], range: 0...999_999, label: "index") {
            case .success(let parsed): index = parsed
            case .failure(let message): return CallTool.Result(content: [.text(message)], isError: true)
            }
            guard let mode = params["mode"]?.stringValue, ["read", "touch", "latch"].contains(mode) else {
                return CallTool.Result(content: [.text("mode must be read, touch or latch")], isError: true)
            }
            let selected = await router.selectTrack(index)
            guard selected.isSuccess else { return CallTool.Result(content: [.text(selected.message)], isError: true) }
            let result = await router.route(operation: "automation.set_mode", params: ["mode": mode])
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "create_stack":
            let kind = params["kind"]?.stringValue ?? "folder"
            guard ["folder", "summing"].contains(kind) else {
                return error("kind must be 'folder' or 'summing'")
            }
            var routed: [String: String]
            switch targetParams(params) {
            case .success(let parsed): routed = parsed
            case .failure(let message): return error(message)
            }
            routed["kind"] = kind
            if params["name"] != nil {
                switch InputValidation.string(params, keys: ["name"], maxLength: 255, label: "name") {
                case .success(let name): routed["name"] = name
                case .failure(let message): return error(message)
                }
            }
            let result = await router.route(operation: "track.create_stack", params: routed)
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "flatten_stack":
            let index: Int
            switch InputValidation.int(params, keys: ["index", "stack"], range: 0...999_999, label: "index") {
            case .success(let parsed): index = parsed
            case .failure(let message): return error(message)
            }
            let kind = await router.route(operation: "track.get_stack_kind", params: ["index": String(index)])
            guard kind.isSuccess else { return error(kind.message) }
            guard kind.message.contains("\"folder\"") else {
                return error("Track \(index) is a summing stack. Flattening it deletes its channel strip and plugins, so do it in Logic if you mean to.")
            }
            let result = await router.route(operation: "track.flatten_stack", params: ["index": String(index)])
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "stack_add", "stack_remove":
            let stack: Int
            let indices: [Int]
            switch InputValidation.int(params, keys: ["stack"], range: 0...999_999, label: "stack") {
            case .success(let parsed): stack = parsed
            case .failure(let message): return error(message)
            }
            switch InputValidation.intList(params, keys: ["indices", "index"], range: 0...999_999, label: "indices") {
            case .success(let parsed): indices = parsed
            case .failure(let message): return error(message)
            }
            return await changeStackMembers(
                stack: stack,
                adding: command == "stack_add" ? indices : [],
                removing: command == "stack_remove" ? indices : [],
                router: router,
                cache: cache
            )

        default:
            return CallTool.Result(
                content: [.text("Unknown track command: \(command). Available: select, create_audio, create_instrument, create_drummer, delete, duplicate, rename, mute, solo, arm, set_color, set_automation, read_automation, write_automation, delete_automation, create_stack, flatten_stack, stack_add, stack_remove")],
                isError: true
            )
        }
    }

    /// Puts one point after the other on the track while Logic is stopped, as if drawn by hand. Logic
    /// connects them with lines.
    private static func drawAutomation(_ routed: [String: String], router: ChannelRouter) async -> CallTool.Result {
        guard let name = routed["name"], let beatsPerBar = routed["beats_per_bar"].flatMap(Int.init),
              let points = routed["points"].flatMap({ try? JSONDecoder().decode([MackieChannel.AutomationPoint].self, from: Data($0.utf8)) }),
              points.count <= 60 else { return error("Give at most 60 points, or play: true to record a longer curve") }
        var places = points.compactMap { EventList.segments($0.position, fill: 1) }
        guard places.count == points.count, let last = places.last else { return error("A position is not valid") }
        // A jump is two points one tick apart.
        for index in places.indices.dropLast().reversed() where places[index] == places[index + 1] {
            places[index] = MackieChannel.shift(places[index], by: -1, beatsPerBar: beatsPerBar)
        }
        guard zip(places, places.dropFirst()).allSatisfy({ $0.lexicographicallyPrecedes($1) }), let first = places.first else {
            return error("At most two points can share a position")
        }
        let channel = routed["parameter"] == nil ? 1 : (routed["slot"].flatMap(Int.init) ?? 0) + 2
        let place = ["", "strip", "instrument"].indices.contains(channel) ? ["", "strip", "instrument"][channel] : "insert \(channel - 2)"
        let old = await router.route(operation: "automation.read_points")
        guard old.isSuccess else { return error("Could not read the track's automation, so nothing was changed: \(old.message)") }
        let before = automationPositions(old.message, place: place, name: name)
        let shown = await router.route(operation: "automation.show", params: ["on": "true"])
        guard shown.isSuccess else { return error(shown.message) }

        func write() async -> String? {
            func run(_ operation: String, _ params: [String: String]) async -> String? {
                let result = await router.route(operation: operation, params: params)
                return result.isSuccess ? nil : result.message
            }
            func plan(_ points: [MackieChannel.DrawnPoint]) -> [String: String] {
                var params = routed
                params["plan"] = (try? JSONEncoder().encode(points)).map { String(decoding: $0, as: UTF8.self) }
                return params
            }
            // What was there before and after the passage stays as it was.
            var edges: [MackieChannel.DrawnPoint] = []
            let start = EventList.dotted(first), end = EventList.dotted(last)
            let ahead = EventList.dotted(MackieChannel.shift(first, by: -1, beatsPerBar: beatsPerBar))
            let behind = EventList.dotted(MackieChannel.shift(last, by: 1, beatsPerBar: beatsPerBar))
            if first != [1, 1, 1, 1], !before.contains(ahead) { edges.append(.init(position: ahead)) }
            if before.contains(where: { !EventEditor.isOrdered($0, end) }), !before.contains(behind) { edges.append(.init(position: behind)) }
            if !edges.isEmpty, let failure = await run("automation.draw", plan(edges)) { return failure }
            // The new points come before the old ones go: if anything fails, nothing is lost, and
            // Logic ignores the Volume fader right after points were deleted.
            let drawn = zip(places, points).map { MackieChannel.DrawnPoint(position: EventList.dotted($0), value: $1.value) }
            if let failure = await run("automation.draw", plan(drawn)) { return failure }
            let keep = drawn.map(\.position)
            if before.contains(where: { EventEditor.isOrdered(start, $0) && EventEditor.isOrdered($0, end) && !keep.contains($0) }) {
                let range = EventEditor.AutomationRequest(channel: channel, parameter: name, from: start, to: end, keep: keep)
                guard let json = try? JSONEncoder().encode(range) else { return "Could not encode the request" }
                if let failure = await run("automation.delete_points", ["request": String(decoding: json, as: UTF8.self)]) { return failure }
            }
            return await run("automation.check", plan(drawn))
        }
        let failure = await write()
        _ = await router.route(operation: "automation.set_mode", params: ["mode": "read"])
        if shown.message == "false" { _ = await router.route(operation: "automation.show", params: ["on": "false"]) }
        if let failure { return error("\(failure). Part of the automation may have been written; check it with read_automation") }
        let read = await router.route(operation: "automation.read_points")
        guard read.isSuccess else { return error("The points were set but could not be read back: \(read.message)") }
        let there = automationPositions(read.message, place: place, name: name)
        let missing = places.map(EventList.dotted).filter { !there.contains($0) }
        guard missing.isEmpty else { return error("Logic did not take the points at \(missing.joined(separator: ", ")).\n" + automationSummary(read.message, name: name)) }
        let inside = there.filter { EventEditor.isOrdered(EventList.dotted(first), $0) && EventEditor.isOrdered($0, EventList.dotted(last)) }
        guard inside.count == places.count else {
            return error("The passage has \(inside.count) points instead of \(places.count).\n" + automationSummary(read.message, name: name))
        }
        return CallTool.Result(content: [.text("Drew \(places.count) points without playing; the track is in Read mode now.\nRead back from Logic, "
            + automationSummary(read.message, name: name))], isError: false)
    }

    /// Positions in read_automation's text of one parameter's points.
    static func automationPositions(_ text: String, place: String, name: String) -> [String] {
        text.split(separator: "\n").compactMap { line in
            let fields = String(line).components(separatedBy: "  ")
            guard fields.count >= 3, fields[1] == place,
                  fields[2].lowercased().hasPrefix(name.lowercased() + " = ") else { return nil }
            return fields[0]
        }
    }

    /// The lines of read_automation about one parameter. A curve has many points, so the middle is left out.
    static func automationSummary(_ text: String, name: String) -> String {
        let lines = text.split(separator: "\n").filter { $0.localizedCaseInsensitiveContains("  \(name) = ") }
        let shown = lines.count <= 40 ? lines : lines.prefix(20) + ["... \(lines.count - 40) more"] + lines.suffix(20)
        return "\(lines.count) points for \(name):\n" + shown.joined(separator: "\n")
    }

    static func automationCurve(_ params: [String: Value]) -> Validation<[String: String]> {
        guard let name = params["name"]?.stringValue ?? params["parameter"]?.stringValue, !name.isEmpty, name.count <= 100 else {
            return .failure("name must be the parameter's name, as get_parameters lists it, or Volume or Pan")
        }
        var routed = ["name": name]
        if let parameter = params["parameter"]?.intValue {
            guard parameter >= 1, params["slot"] == nil || (1...9).contains(params["slot"]?.intValue ?? 0) else {
                return .failure("parameter counts from 1 and slot is 1-9")
            }
            routed["parameter"] = String(parameter)
            if let slot = params["slot"]?.intValue { routed["slot"] = String(slot) }
        } else {
            guard let strip = ["Volume", "Pan"].first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
                return .failure("Give parameter (its number) and name, as get_parameters lists them. Only Volume and Pan work by name alone")
            }
            routed["name"] = strip
        }
        var points: [MackieChannel.AutomationPoint] = []
        for (index, item) in (params["points"]?.arrayValue ?? []).enumerated() {
            let value = item.objectValue?["value"]
            guard let position = MIDIDispatcher.position(item.objectValue?["position"]), EventList.segments(position, fill: 1) != nil,
                  let number = value?.doubleValue ?? value?.intValue.map(Double.init), (0...1).contains(number) else {
                return .failure("Point \(index + 1) needs position (\"17\" or \"17.1.1.1\") and value 0-1")
            }
            if let last = points.last, !EventEditor.isOrdered(last.position, position) { return .failure("The points must be in order") }
            points.append(.init(position: position, value: number))
        }
        guard (2...500).contains(points.count), let json = try? JSONEncoder().encode(points) else { return .failure("Give 2-500 points") }
        routed["points"] = String(decoding: json, as: UTF8.self)
        return .success(routed)
    }

    static func automationRange(_ params: [String: Value]) -> Validation<EventEditor.AutomationRequest> {
        guard let name = params["name"]?.stringValue, !name.isEmpty, name.count <= 100 else {
            return .failure("name must be a parameter's name, as read_automation shows it")
        }
        let channel: Int
        if params["on"]?.stringValue == "strip" { channel = 1 }
        else if params["on"]?.stringValue == "instrument" { channel = 2 }
        else if let slot = params["on"]?.intValue, (1...15).contains(slot) { channel = slot + 2 }
        else { return .failure("on must be \"strip\", \"instrument\" or an insert's number, as read_automation shows it") }
        guard let from = MIDIDispatcher.position(params["from"]), let to = MIDIDispatcher.position(params["to"]),
              EventEditor.isOrdered(from, to) else {
            return .failure("from and to must be like \"17\" or \"17.1.1.1\", in order")
        }
        return .success(.init(channel: channel, parameter: name, from: from, to: to))
    }

    /// Logic's track color palette: 4 rows of 24, numbered 1-96 left to right,
    /// top row first. The top row is the brightest.
    static let colorRange = 1...96

    /// Validate { indices } / { index } / { use_selection: true } into channel params.
    static func targetParams(_ params: [String: Value]) -> Validation<[String: String]> {
        if params["indices"] != nil || params["index"] != nil {
            switch InputValidation.intList(params, keys: ["indices", "index"], range: 0...999_999, label: "indices") {
            case .success(let indices): return .success(["indices": indices.map(String.init).joined(separator: ",")])
            case .failure(let message): return .failure(message)
            }
        }
        if params["use_selection"]?.boolValue == true {
            return .success(["use_selection": "true"])
        }
        return .failure("indices is required (or use_selection: true)")
    }

    /// Rows the channel reports it colored: `{"tracks":[0,1],...}`.
    static func coloredRows(_ message: String) -> [Int] {
        struct Colored: Decodable { let tracks: [Int] }
        return (try? JSONDecoder().decode(Colored.self, from: Data(message.utf8)))?.tracks ?? []
    }

    /// Record a color against the tracks now at `rows`. Re-reads Logic first,
    /// because a stack or rename since the last poll moves rows around.
    static func recordColor(_ color: Int, rows: [Int], router: ChannelRouter, cache: StateCache) async {
        guard !rows.isEmpty, case .success(let tracks) = await refreshTracks(router: router, cache: cache) else { return }
        for index in rows where tracks.indices.contains(index) {
            await cache.recordAssignedColor(color, forTrackNamed: tracks[index].name)
        }
    }

    /// Re-read the track list from Logic into the cache.
    @discardableResult
    static func refreshTracks(router: ChannelRouter, cache: StateCache) async -> Validation<[TrackState]> {
        let result = await router.route(operation: "track.get_tracks")
        guard result.isSuccess else { return .failure(result.message) }
        guard let tracks = try? JSONDecoder().decode([TrackState].self, from: Data(result.message.utf8)) else {
            return .failure("Could not read the track list")
        }
        await cache.updateTracks(tracks)
        return .success(await cache.getTracks())
    }

    /// Logic has no command that moves a track into or out of a stack, so this
    /// flattens the folder stack and stacks the new set of tracks again. It works
    /// in Logic's track numbers, which stay put while stacks open and close.
    /// Summing stacks are refused: flattening one deletes its channel strip and plugins.
    private static func changeStackMembers(
        stack: Int,
        adding: [Int],
        removing: [Int],
        router: ChannelRouter,
        cache: StateCache
    ) async -> CallTool.Result {
        let before: [TrackState]
        switch await refreshTracks(router: router, cache: cache) {
        case .success(let fresh): before = fresh
        case .failure(let message): return error(message)
        }
        guard before.indices.contains(stack), before[stack].isStack, let stackNumber = before[stack].number else {
            return error("Track \(stack) is not a track stack")
        }
        if let bad = (adding + removing).first(where: { !before.indices.contains($0) || $0 == stack || before[$0].number == nil }) {
            return error("Track \(bad) cannot be moved in or out of stack \(stack)")
        }
        if let nested = adding.first(where: { before[$0].isStack }) {
            return error("Track \(nested) is a stack itself")
        }
        let addNumbers = adding.compactMap { before[$0].number }
        let removeNumbers = removing.compactMap { before[$0].number }

        let closed = await router.route(operation: "track.close_stacks")
        guard closed.isSuccess else { return error(closed.message) }
        let tracks: [TrackState]
        switch await refreshTracks(router: router, cache: cache) {
        case .success(let fresh): tracks = fresh
        case .failure(let message): return error(message)
        }
        let contents = SessionOrganizer.stackContents(tracks)
        guard let stackRow = tracks.firstIndex(where: { $0.number == stackNumber }),
              let members = contents[stackNumber] else {
            return error("Could not count the tracks in stack \(stack)")
        }
        if let outsider = removeNumbers.first(where: { !members.contains($0) }) {
            return error("Track number \(outsider) is not in stack \(stack)")
        }
        if let taken = addNumbers.first(where: { number in contents.values.contains { $0.contains(number) } }) {
            return error("Track number \(taken) is already in a stack")
        }
        let kind = await router.route(operation: "track.get_stack_kind", params: ["index": String(stackRow)])
        guard kind.isSuccess else { return error(kind.message) }
        guard kind.message.contains("\"folder\"") else {
            return error("Stack \(stack) is a summing stack. Rebuilding it would delete its channel strip and plugins, so add or remove its tracks in Logic by dragging.")
        }
        guard let newNumbers = SessionOrganizer.rebuildNumbers(
            stack: stackNumber, contents: members, adding: addNumbers, removing: removeNumbers
        ) else {
            return error("That would leave stack \(stack) empty. Use flatten_stack to remove the stack.")
        }
        let flattened = await router.route(operation: "track.flatten_stack", params: ["index": String(stackRow)])
        guard flattened.isSuccess else { return error(flattened.message) }
        let loose: [TrackState]
        switch await refreshTracks(router: router, cache: cache) {
        case .success(let fresh): loose = fresh
        case .failure(let message): return error("Flattened stack \(stack) but could not read the tracks again: \(message)")
        }
        let rows = newNumbers.compactMap { number in loose.firstIndex { $0.number == number } }
        guard rows.count == newNumbers.count else {
            return error("Flattened stack \(stack) but could not find all of its tracks again. They are loose, in their original order.")
        }
        let created = await router.route(operation: "track.create_stack", params: [
            "indices": rows.map(String.init).joined(separator: ","),
            "kind": "folder",
            "name": before[stack].name,
        ])
        guard created.isSuccess else {
            return error("Flattened stack \(stack) but could not rebuild it (\(created.message)). Its tracks are now loose, in their original order.")
        }
        return CallTool.Result(content: [.text(created.message)], isError: false)
    }

    private static func error(_ message: String) -> CallTool.Result {
        CallTool.Result(content: [.text(message)], isError: true)
    }
}
