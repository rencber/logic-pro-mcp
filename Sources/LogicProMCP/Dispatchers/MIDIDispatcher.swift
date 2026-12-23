import Foundation
import MCP

struct MIDIDispatcher {
    /// Reads { name, notes: [{pitch, start, length, velocity}], controls: [{controller, value, start}] }.
    static func noteSequence(_ params: [String: Value]) -> Validation<NoteSequence> {
        func number(_ value: Value?) -> Double? { value?.doubleValue ?? value?.intValue.map(Double.init) }
        guard let items = params["notes"]?.arrayValue, !items.isEmpty, items.count <= 5000 else {
            return .failure("notes must be a list of 1-5000 notes")
        }
        var sequence = NoteSequence(name: params["name"]?.stringValue ?? "Notes", notes: [], controls: [])
        guard sequence.name.count <= 100 else { return .failure("name must be 100 characters or fewer") }
        for (index, item) in items.enumerated() {
            let note = item.objectValue ?? [:]
            let velocity = note["velocity"] == nil ? 100 : note["velocity"]?.intValue
            guard let pitch = note["pitch"]?.intValue, (0...127).contains(pitch),
                  let start = number(note["start"]), (0...10_000).contains(start),
                  let length = number(note["length"]), length > 0, length <= 10_000,
                  let velocity, (1...127).contains(velocity) else {
                return .failure("Note \(index + 1) needs pitch 0-127, start and length in beats, and velocity 1-127 (default 100)")
            }
            sequence.notes.append(.init(pitch: pitch, start: start, length: length, velocity: velocity))
        }
        for (index, item) in (params["controls"]?.arrayValue ?? []).enumerated() {
            let control = item.objectValue ?? [:]
            guard let controller = control["controller"]?.intValue, (0...127).contains(controller),
                  let value = control["value"]?.intValue, (0...127).contains(value),
                  let start = number(control["start"]), (0...10_000).contains(start) else {
                return .failure("Control \(index + 1) needs controller 0-127, value 0-127 and start in beats")
            }
            sequence.controls.append(.init(controller: controller, value: value, start: start))
        }
        return .success(sequence)
    }

    /// {region: name, track: 0-based, region_start: "17"}, at least one of them.
    static func regionTarget(_ params: [String: Value]) -> Validation<EventEditor.RegionTarget> {
        let target = EventEditor.RegionTarget(
            name: params["region"]?.stringValue, track: params["track"]?.intValue, position: position(params["region_start"])
        )
        guard target != EventEditor.RegionTarget() else { return .failure("Say which region: region (its name), track, region_start or a mix") }
        if params["region_start"] != nil, target.position.flatMap({ EventList.segments($0, fill: 1) }) == nil {
            return .failure("region_start must be a bar, or bar.beat.division.tick")
        }
        return .success(target)
    }

    /// A position or length may be given as a whole number of bars.
    static func position(_ value: Value?) -> String? { value?.stringValue ?? value?.intValue.map(String.init) }

    private static func note(_ value: Value?, _ label: String) -> Validation<EventEditor.Note> {
        let fields = value?.objectValue ?? [:]
        let note = EventEditor.Note(
            position: position(fields["position"]), pitch: fields["pitch"]?.intValue,
            velocity: fields["velocity"]?.intValue, length: position(fields["length"])
        )
        let unread = fields.keys.filter { !["position", "pitch", "velocity", "length"].contains($0) }
        guard unread.isEmpty else { return .failure("\(label): unknown \(unread.sorted().joined(separator: ", "))") }
        guard (fields["pitch"] == nil) == (note.pitch == nil), (0...127).contains(note.pitch ?? 0),
              (fields["velocity"] == nil) == (note.velocity == nil), (1...127).contains(note.velocity ?? 1) else {
            return .failure("\(label): pitch must be 0-127 and velocity 1-127")
        }
        if fields["position"] != nil, note.position.flatMap({ EventList.segments($0, fill: 1) }) == nil {
            return .failure("\(label): position must be like \"17.1.1.1\" (bar.beat.division.tick, each from 1)")
        }
        if fields["length"] != nil {
            guard let length = note.length.flatMap({ EventList.segments($0, fill: 0) }), length.contains(where: { $0 > 0 }) else {
                return .failure("\(label): length must be like \"0.1.0.0\" (bars.beats.divisions.ticks) and longer than nothing")
            }
        }
        return .success(note)
    }

    static func noteRequest(_ params: [String: Value]) -> Validation<EventEditor.NoteRequest> {
        var request = EventEditor.NoteRequest(region: .init(), changes: [], add: [])
        switch regionTarget(params) {
        case .success(let target): request.region = target
        case .failure(let message): return .failure(message)
        }
        for (index, item) in (params["changes"]?.arrayValue ?? []).enumerated() {
            let label = "Change \(index + 1)"
            guard case .object(var fields) = item else { return .failure("\(label) must be an object") }
            let to = fields.removeValue(forKey: "to"), delete = fields.removeValue(forKey: "delete")?.boolValue
            guard (to != nil) != (delete == true) else { return .failure("\(label) needs either to: {...} or delete: true") }
            let current: EventEditor.Note
            switch note(.object(fields), label) {
            case .success(let value): current = value
            case .failure(let message): return .failure(message)
            }
            guard current.position != nil, current.pitch != nil else {
                return .failure("\(label) needs the note's current position and pitch, as read_notes shows them")
            }
            var change = EventEditor.NoteChange(note: current, to: nil)
            if let to {
                switch note(to, label) {
                case .success(let value): change.to = value
                case .failure(let message): return .failure(message)
                }
                guard change.to != EventEditor.Note() else { return .failure("\(label): to is empty") }
            }
            request.changes.append(change)
        }
        for (index, item) in (params["add"]?.arrayValue ?? []).enumerated() {
            let label = "New note \(index + 1)"
            switch note(item, label) {
            case .success(var value):
                guard value.position != nil, value.pitch != nil, value.length != nil else {
                    return .failure("\(label) needs position, pitch and length")
                }
                value.velocity = value.velocity ?? 100
                request.add.append(value)
            case .failure(let message): return .failure(message)
            }
        }
        let count = request.changes.count + request.add.count
        guard (1...200).contains(count) else { return .failure("Give 1-200 changes and new notes") }
        return .success(request)
    }

    private struct Written: Decodable { let track: Int }

    /// Logic only imports onto a new track, so the region is cut from there and pasted where it belongs.
    private static func moveNewRegion(
        _ written: String, to target: Int, bar: Int, notes: Int, router: ChannelRouter
    ) async -> CallTool.Result {
        guard let source = (try? JSONDecoder().decode(Written.self, from: Data(written.utf8)))?.track else { return error(written) }
        let left = "The notes are on a new track, \(source), instead."
        let cut = await router.route(
            operation: "region.cut", params: ["track": String(source), "bar": String(bar), "target": String(target)]
        )
        guard cut.isSuccess else { return error("\(cut.message). \(left)") }
        let selected = await router.selectTrack(target)
        let moved = await router.route(operation: "transport.goto_position", params: ["position": "\(bar).1.1.1"])
        guard selected.isSuccess, case .success = moved else {
            return error("The region was cut from track \(source) but the way to track \(target) failed. It is on Logic's clipboard: "
                + "select track \(target), go to bar \(bar) and choose Edit > Paste.")
        }
        let pasted = await router.route(operation: "region.paste", params: ["track": String(target), "bar": String(bar)])
        guard pasted.isSuccess else {
            return error("\(pasted.message). It is on Logic's clipboard: select track \(target), go to bar \(bar) and choose Edit > Paste.")
        }
        let removed = await router.route(operation: "track.delete", params: ["index": String(source), "only_if_empty": "true"])
        let result = "{\"track\":\(target),\"notes\":\(notes)}"
        return CallTool.Result(content: [.text(removed.isSuccess ? result
            : result + "\nThe empty track \(source) that Logic made on the way could not be deleted: \(removed.message)")], isError: false)
    }

    private static func edit<T: Encodable>(_ operation: String, _ request: T, _ router: ChannelRouter) async -> CallTool.Result {
        guard let json = try? JSONEncoder().encode(request) else { return error("Could not encode the request") }
        let result = await router.route(operation: operation, params: ["request": String(decoding: json, as: UTF8.self)])
        return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)
    }

    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache
    ) async -> CallTool.Result {
        switch command {
        case "send_note":
            let note: Int
            let velocity: Int
            let channel: Int
            let durationMs: Int
            switch InputValidation.int(params, keys: ["note"], default: 60, range: 0...127, label: "note") {
            case .success(let value): note = value
            case .failure(let message): return error(message)
            }
            switch InputValidation.int(params, keys: ["velocity"], default: 100, range: 0...127, label: "velocity") {
            case .success(let value): velocity = value
            case .failure(let message): return error(message)
            }
            switch InputValidation.midiChannel(params) {
            case .success(let value): channel = value
            case .failure(let message): return error(message)
            }
            switch InputValidation.int(params, keys: ["duration_ms"], default: 500, range: 0...10_000, label: "duration_ms") {
            case .success(let value): durationMs = value
            case .failure(let message): return error(message)
            }
            let result = await router.route(
                operation: "midi.send_note",
                params: [
                    "note": String(note),
                    "velocity": String(velocity),
                    "channel": String(channel),
                    "duration_ms": String(durationMs),
                ]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "list_regions":
            let result = await router.route(operation: "region.list")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "read_notes":
            switch regionTarget(params) {
            case .success(let target): return await edit("region.read_notes", target, router)
            case .failure(let message): return error(message)
            }

        case "edit_notes":
            switch noteRequest(params) {
            case .success(let request):
                if let position = request.add.first?.position, let failure = await router.goToBar(of: position) { return error(failure) }
                return await edit("region.edit_notes", request, router)
            case .failure(let message): return error(message)
            }

        case "write_notes":
            let sequence: NoteSequence
            switch noteSequence(params) {
            case .success(let value): sequence = value
            case .failure(let message): return error(message)
            }
            let bar: Int
            switch InputValidation.int(params, keys: ["bar"], range: 1...999, label: "bar") {
            case .success(let value): bar = value
            case .failure(let message): return error(message)
            }
            guard let json = try? JSONEncoder().encode(sequence) else { return error("Could not encode the notes") }
            var target: Int?
            if params["track"] != nil {
                switch InputValidation.int(params, keys: ["track"], range: 0...999_999, label: "track") {
                case .success(let value): target = value
                case .failure(let message): return error(message)
                }
                // Before anything is written, make sure the track is there.
                let selected = await router.selectTrack(target ?? 0)
                guard selected.isSuccess else { return error(selected.message) }
            }
            // The region starts at the playhead, so a jump Logic did not confirm is not enough.
            guard case .success = await router.route(operation: "transport.goto_position", params: ["position": "\(bar).1.1.1"]) else {
                return error("Could not confirm that the playhead is at bar \(bar), so nothing was written")
            }
            let result = await router.route(
                operation: "region.write_notes", params: ["sequence": String(decoding: json, as: UTF8.self)]
            )
            if let target, result.isSuccess {
                return await moveNewRegion(result.message, to: target, bar: bar, notes: sequence.notes.count, router: router)
            }
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "send_chord":
            let notesStr: String
            let velocity: Int
            let channel: Int
            let durationMs: Int
            switch InputValidation.midiNotes(params) {
            case .success(let value): notesStr = value
            case .failure(let message): return error(message)
            }
            switch InputValidation.int(params, keys: ["velocity"], default: 100, range: 0...127, label: "velocity") {
            case .success(let value): velocity = value
            case .failure(let message): return error(message)
            }
            switch InputValidation.midiChannel(params) {
            case .success(let value): channel = value
            case .failure(let message): return error(message)
            }
            switch InputValidation.int(params, keys: ["duration_ms"], default: 500, range: 0...10_000, label: "duration_ms") {
            case .success(let value): durationMs = value
            case .failure(let message): return error(message)
            }
            let result = await router.route(
                operation: "midi.send_chord",
                params: [
                    "notes": notesStr,
                    "velocity": String(velocity),
                    "channel": String(channel),
                    "duration_ms": String(durationMs),
                ]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "send_cc":
            let controller: Int
            let value: Int
            let channel: Int
            switch InputValidation.int(params, keys: ["controller"], default: 0, range: 0...127, label: "controller") {
            case .success(let parsed): controller = parsed
            case .failure(let message): return error(message)
            }
            switch InputValidation.int(params, keys: ["value"], default: 0, range: 0...127, label: "value") {
            case .success(let parsed): value = parsed
            case .failure(let message): return error(message)
            }
            switch InputValidation.midiChannel(params) {
            case .success(let parsed): channel = parsed
            case .failure(let message): return error(message)
            }
            let result = await router.route(
                operation: "midi.send_cc",
                params: [
                    "controller": String(controller),
                    "value": String(value),
                    "channel": String(channel),
                ]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "send_program_change":
            let program: Int
            let channel: Int
            switch InputValidation.int(params, keys: ["program"], default: 0, range: 0...127, label: "program") {
            case .success(let value): program = value
            case .failure(let message): return error(message)
            }
            switch InputValidation.midiChannel(params) {
            case .success(let value): channel = value
            case .failure(let message): return error(message)
            }
            let result = await router.route(
                operation: "midi.send_program_change",
                params: ["program": String(program), "channel": String(channel)]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "send_pitch_bend":
            let value: Int
            let channel: Int
            switch InputValidation.int(params, keys: ["value"], default: 0, range: -8192...8191, label: "value") {
            case .success(let parsed): value = parsed
            case .failure(let message): return error(message)
            }
            switch InputValidation.midiChannel(params) {
            case .success(let parsed): channel = parsed
            case .failure(let message): return error(message)
            }
            let result = await router.route(
                operation: "midi.send_pitch_bend",
                params: ["value": String(value), "channel": String(channel)]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "send_aftertouch":
            let value: Int
            let channel: Int
            switch InputValidation.int(params, keys: ["value"], default: 0, range: 0...127, label: "value") {
            case .success(let parsed): value = parsed
            case .failure(let message): return error(message)
            }
            switch InputValidation.midiChannel(params) {
            case .success(let parsed): channel = parsed
            case .failure(let message): return error(message)
            }
            let result = await router.route(
                operation: "midi.send_aftertouch",
                params: ["value": String(value), "channel": String(channel)]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "send_sysex":
            let data: String
            if let bytes = params["bytes"]?.arrayValue {
                let parsed = bytes.compactMap(\.intValue)
                guard parsed.count == bytes.count, parsed.count <= 1_024,
                      parsed.allSatisfy({ (0...255).contains($0) }) else {
                    return error("bytes must contain at most 1024 values between 0 and 255")
                }
                data = parsed.map { String(format: "%02X", $0) }.joined(separator: " ")
            } else {
                data = params["data"]?.stringValue ?? ""
            }
            let tokens = data.split { $0 == " " || $0 == "," || $0 == "\n" || $0 == "\t" }
            let parsed = tokens.compactMap { UInt8($0, radix: 16) }
            guard parsed.count == tokens.count, (2...1_024).contains(parsed.count),
                  parsed.first == 0xF0, parsed.last == 0xF7 else {
                return error("SysEx must be 2-1024 hex bytes starting with F0 and ending with F7")
            }
            let result = await router.route(
                operation: "midi.send_sysex",
                params: ["data": parsed.map { String(format: "%02X", $0) }.joined(separator: " ")]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "create_virtual_port":
            let name: String
            switch InputValidation.string(params, keys: ["name"], default: "Virtual Port", maxLength: 64, label: "name") {
            case .success(let value): name = value
            case .failure(let message): return error(message)
            }
            let result = await router.route(
                operation: "midi.create_virtual_port",
                params: ["name": name]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "mmc_play":
            let result = await router.route(operation: "mmc.play")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "mmc_stop":
            let result = await router.route(operation: "mmc.stop")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "mmc_record":
            let result = await router.route(operation: "mmc.record_strobe")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "mmc_locate":
            if params["bar"] != nil {
                return error("mmc_locate requires time as HH:MM:SS:FF; bar positions cannot be converted without tempo and time-signature context")
            }
            let time = params["time"]?.stringValue ?? "00:00:00:00"
            let result = await router.route(
                operation: "mmc.locate",
                params: ["time": time]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        default:
            return CallTool.Result(
                content: [.text("Unknown MIDI command: \(command). Available: write_notes, list_regions, read_notes, edit_notes, send_note, send_chord, send_cc, send_program_change, send_pitch_bend, send_aftertouch, send_sysex, create_virtual_port, mmc_play, mmc_stop, mmc_record, mmc_locate")],
                isError: true
            )
        }
    }

    private static func error(_ message: String) -> CallTool.Result {
        CallTool.Result(content: [.text(message)], isError: true)
    }
}
