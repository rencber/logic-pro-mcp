import ApplicationServices
import Foundation

/// Reads and changes existing notes and automation points through the Event List. Every request is
/// checked in full before the first change, and every change is read back.
enum EventEditor {
    typealias Failure = EventList.Failure

    struct RegionTarget: Codable, Equatable {
        var name: String?
        /// 0-based, as everywhere else in this server.
        var track: Int?
        /// Where the region starts, "17" or "17.1.1.1".
        var position: String?

        func matches(_ region: EventList.Region) -> Bool {
            if let name, name.caseInsensitiveCompare(region.name) != .orderedSame { return false }
            if let track, region.track != String(track + 1) { return false }
            if let position, EventList.segments(position, fill: 1) != EventList.segments(region.position, fill: 1) { return false }
            return true
        }
    }

    struct Note: Codable, Equatable {
        var position: String?
        var pitch: Int?
        var velocity: Int?
        var length: String?
    }

    struct NoteChange: Codable, Equatable {
        /// The note as it is now: position and pitch, plus velocity or length to tell doubles apart.
        var note: Note
        /// What to change; nil deletes the note.
        var to: Note?
    }

    struct NoteRequest: Codable, Equatable {
        var region: RegionTarget
        var changes: [NoteChange]
        var add: [Note]
    }

    struct AutomationRequest: Codable, Equatable {
        /// 1 is the channel strip, 2 the instrument, 3 the first insert, as Logic numbers them.
        var channel: Int
        var parameter: String
        var from: String
        var to: String
        /// Points at these positions stay.
        var keep: [String]?
    }

    // MARK: - Text

    static let pitchNames = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]

    /// Logic calls middle C (60) C3.
    static func pitchName(_ pitch: Int) -> String { "\(pitchNames[pitch % 12])\(pitch / 12 - 2)" }

    static func describe(_ event: EventList.Event) -> String {
        switch event.kind {
        case "Note":
            let pitch = event.number ?? 0
            return "\(event.position)  \(pitchName(pitch)) (pitch \(pitch))  velocity \(event.value ?? 0)  length \(event.length ?? "?")"
        default:
            return "\(event.position)  \(event.kind) \(event.info.isEmpty ? "\(event.number ?? 0)" : event.info)  value \(event.value ?? 0)"
        }
    }

    static func describe(_ region: EventList.Region) -> String {
        "\"\(region.name)\"  track \((Int(region.track) ?? 0) - 1)  starts \(region.position)  length \(region.length)"
    }

    static func matches(_ note: Note, _ event: EventList.Event) -> Bool {
        guard event.kind == "Note", event.number == note.pitch,
              let position = note.position,
              EventList.segments(position, fill: 1) == EventList.segments(event.position, fill: 1) else { return false }
        if let velocity = note.velocity, velocity != event.value { return false }
        if let length = note.length,
           EventList.segments(length, fill: 0) != EventList.segments(event.length ?? "", fill: 0) { return false }
        return true
    }

    // MARK: - Regions and notes

    private static func withRegions<T>(_ body: (EventList) async throws -> T) async throws -> T {
        let (list, opened) = try await EventList.forRegions()
        let hidden = list.showAll()
        let kind = list.kindToCreate
        // Otherwise the instrument plays every step of a change.
        let playedOut = await list.setMIDIOut(false)
        func restore() async {
            if let playedOut { _ = await list.setMIDIOut(playedOut) }
            await list.restoreKind(kind)
            hidden.forEach { AXHelpers.performAction($0, kAXPressAction) }
            if opened { EventList.close(list.window) }
        }
        do {
            let result = try await body(list)
            await restore()
            return result
        } catch {
            await restore()
            throw error
        }
    }

    private static func find(
        _ target: RegionTarget, in regions: [(row: AXUIElement, region: EventList.Region)]
    ) throws -> (row: AXUIElement, region: EventList.Region) {
        let matches = regions.filter { target.matches($0.region) }
        guard let match = matches.first, matches.count == 1 else {
            let shown = (matches.isEmpty ? regions : matches).prefix(60).map { describe($0.region) }.joined(separator: "\n")
            throw Failure(message: (matches.isEmpty ? "No region fits. The project has:\n" : "More than one region fits; add track or position:\n") + shown)
        }
        return match
    }

    private static func enter(_ target: RegionTarget, in list: EventList) async throws -> EventList.Region {
        let match = try find(target, in: try await list.regions())
        try await list.enter(match.row)
        return match.region
    }

    static func listRegions() async throws -> String {
        try await withRegions { list in
            let regions = try await list.regions().map(\.region)
            return regions.isEmpty ? "The project has no regions" : regions.map(describe).joined(separator: "\n")
        }
    }

    /// The bars a region touches, for telling whether two overlap.
    static func bars(_ region: EventList.Region) -> Range<Int>? {
        guard let start = EventList.segments(region.position, fill: 1), let length = EventList.segments(region.length, fill: 0) else { return nil }
        let partial = start.dropFirst().contains { $0 > 1 } || length.dropFirst().contains { $0 > 0 }
        return start[0]..<(start[0] + max(length[0] + (partial ? 1 : 0), 1))
    }

    /// Finds the region that starts at `bar` on `track` and selects it, once nothing on `target` is in its way.
    static func prepareMove(from track: Int, bar: Int, to target: Int) async throws {
        try await withRegions { list in
            let regions = try await list.regions()
            let place = RegionTarget(name: nil, track: track, position: String(bar))
            guard let moving = regions.first(where: { place.matches($0.region) }), let span = bars(moving.region) else {
                throw Failure(message: "The new region was not found")
            }
            if let other = regions.first(where: { $0.region.track == String(target + 1) && bars($0.region)?.overlaps(span) == true }) {
                throw Failure(message: "\(describe(other.region)) is in the way there")
            }
            try await list.enter(moving.row)
        }
    }

    /// Selects this region and nothing else, also when others are selected off screen.
    static func select(_ target: RegionTarget) async throws {
        try await withRegions { list in
            let matching = try await list.regions().filter { target.matches($0.region) }
            guard matching.count == 1 else { throw Failure(message: "\(matching.count) regions match") }
            try await list.enter(matching[0].row)
        }
    }

    /// Selects one region, audio or MIDI, and says which it is.
    static func pick(_ target: RegionTarget) async throws -> (region: EventList.Region, name: String) {
        try await withRegions { list in
            let match = try find(target, in: try await list.regions())
            try await list.pick(match.row)
            return (match.region, match.region.name)
        }
    }

    static func selectOnly(_ target: RegionTarget) async throws -> String { describe(try await pick(target).region) }

    static func find(on track: Int, at position: String) async throws -> EventList.Region? {
        try await withRegions { list in
            let place = RegionTarget(name: nil, track: track, position: position)
            return try await list.regions().first { place.matches($0.region) }?.region
        }
    }

    static func starts(named name: String) async throws -> [String] {
        try await withRegions { list in try await list.regions().filter { $0.region.name == name }.map(\.region.position) }
    }

    static func hasRegion(on track: Int) async throws -> Bool {
        try await withRegions { list in try await list.regions().contains { $0.region.track == String(track + 1) } }
    }

    static func hasRegion(on track: Int, bar: Int) async throws -> Bool {
        try await withRegions { list in
            let place = RegionTarget(name: nil, track: track, position: String(bar))
            return try await list.regions().contains { place.matches($0.region) }
        }
    }

    static func readNotes(_ target: RegionTarget) async throws -> String {
        try await withRegions { list in
            let region = try await enter(target, in: list)
            let events = try await list.events()
            return "\(describe(region)), \(events.count) events:\n" + events.map(describe).joined(separator: "\n")
        }
    }

    static func editNotes(_ request: NoteRequest) async throws -> String {
        try await withRegions { list in
            let region = try await enter(request.region, in: list)
            let events = try await list.events()
            for change in request.changes {
                let found = events.filter { matches(change.note, $0) }
                // Notes that are the same in every way can stand in for each other.
                guard let first = found.first, found.allSatisfy({ $0 == first }) else {
                    throw Failure(message: "\(describe(region)) has \(found.isEmpty ? "no" : "more than one") note at "
                        + "\(change.note.position ?? "?") with pitch \(change.note.pitch ?? -1)"
                        + (found.isEmpty ? "" : "; add its velocity or length") + ". Nothing was changed.")
                }
            }
            var done: [String] = []
            do {
                for change in request.changes {
                    guard let row = await list.row(where: { matches(change.note, $0) }) else {
                        throw Failure(message: "The note at \(change.note.position ?? "?") is gone")
                    }
                    let before = EventList.event(row).map(describe) ?? ""
                    guard let to = change.to else {
                        try await list.delete(row)
                        done.append("deleted: \(before)")
                        continue
                    }
                    try await list.select(row)
                    try await apply(to, to: list)
                    done.append("\(before)  ->  \(try await read(list, expecting: to))")
                }
                for note in request.add {
                    try await list.create(kind: "Notes")
                    do {
                        try await apply(note, to: list)
                        done.append("added: \(try await read(list, expecting: note))")
                    } catch {
                        await list.deleteSelected()
                        throw error
                    }
                }
            } catch let failure as Failure {
                throw Failure(message: failure.message + (done.isEmpty ? "" : "\nAlready done:\n" + done.joined(separator: "\n")))
            }
            return "\(describe(region)), read back from Logic:\n" + done.joined(separator: "\n")
        }
    }

    private static func apply(_ note: Note, to list: EventList) async throws {
        if let pitch = note.pitch { try await list.set(.number, to: pitch) }
        if let velocity = note.velocity { try await list.set(.value, to: velocity, velocity: true) }
        if let length = note.length.flatMap({ EventList.segments($0, fill: 0) }) { try await list.set(.length, to: length) }
        // Last, because it can move the note to another row.
        if let position = note.position.flatMap({ EventList.segments($0, fill: 1) }) { try await list.set(.position, to: position) }
    }

    private static func read(_ list: EventList, expecting note: Note) async throws -> String {
        guard let event = await list.selectedEvent() else { throw Failure(message: "Logic no longer shows the note") }
        var wanted = note
        wanted.position = note.position ?? event.position
        wanted.pitch = note.pitch ?? event.number
        guard matches(wanted, event) else { throw Failure(message: "Logic shows \(describe(event)) instead of the note asked for") }
        return describe(event)
    }

    // MARK: - Automation

    static func readAutomation() async throws -> String {
        let list = try await EventList.forAutomation()
        defer { EventList.close(list.window) }
        let events = try await list.events()
        return events.isEmpty ? "The track has no automation" : "\(events.count) points:\n" + events.map(describePoint).joined(separator: "\n")
    }

    static func describePoint(_ event: EventList.Event) -> String {
        let place = switch event.channel ?? 0 {
        case 1: "strip"
        case 2: "instrument"
        case let channel: "insert \(channel - 2)"
        }
        return "\(event.position)  \(place)  \(event.info.isEmpty ? "parameter \(event.number ?? 0)" : event.info) = \(event.value ?? 0)"
    }

    /// "17.1.1.1" is later than "9.1.1.1", which text order gets wrong.
    static func isOrdered(_ a: String, _ b: String) -> Bool {
        guard let a = EventList.segments(a, fill: 1), let b = EventList.segments(b, fill: 1) else { return false }
        return !b.lexicographicallyPrecedes(a)
    }

    /// Deletes a parameter's points between two positions. Points are never made or changed here: a
    /// point set up by hand in this list passes through other parameters, sends each its value, and
    /// has crashed Logic.
    static func deleteAutomation(_ request: AutomationRequest) async throws -> String {
        let list = try await EventList.forAutomation()
        defer { EventList.close(list.window) }
        guard let playedOut = await list.setMIDIOut(false) else {
            throw Failure(message: "Could not turn off the Automation Event List's MIDI Out, so nothing was changed.")
        }
        var removed: [EventList.Event] = [], failure: Failure?
        let events: [EventList.Event]
        do { events = try await list.events() } catch {
            _ = await list.setMIDIOut(playedOut)
            throw error
        }
        for event in events where event.info.caseInsensitiveCompare(request.parameter) == .orderedSame
            && event.channel == request.channel && isOrdered(request.from, event.position) && isOrdered(event.position, request.to)
            && !(request.keep ?? []).contains(event.position) {
            guard let row = await list.row(where: { $0 == event }) else { continue }
            do { try await list.delete(row); removed.append(event) } catch let error as Failure { failure = error; break }
        }
        _ = await list.setMIDIOut(playedOut)
        if let failure { throw Failure(message: failure.message + " \(removed.count) points were deleted before that.") }
        guard !removed.isEmpty else { throw Failure(message: "\(request.parameter) has no points between \(request.from) and \(request.to). Nothing was changed.") }
        return "Deleted \(removed.count) points:\n" + removed.map(describePoint).joined(separator: "\n")
    }
}
