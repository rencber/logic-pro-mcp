import Foundation

/// Notes and controller moves to write into a Logic region, and the MIDI file that carries them.
struct NoteSequence: Codable, Sendable, Equatable {
    struct Note: Codable, Sendable, Equatable {
        var pitch: Int
        /// Beats from the start of the region, in quarter notes.
        var start: Double
        var length: Double
        var velocity: Int
    }
    struct Control: Codable, Sendable, Equatable {
        var controller: Int
        var value: Int
        var start: Double
    }

    var name: String
    var notes: [Note]
    var controls: [Control]

    static let ticksPerBeat = 480

    func midiFile() -> Data {
        var events: [(tick: Int, order: Int, bytes: [UInt8])] = []
        func tick(_ beats: Double) -> Int { Int((beats * Double(Self.ticksPerBeat)).rounded()) }
        for note in notes {
            let start = tick(note.start)
            // A note's end comes before another's start on the same tick, so repeats stay separate.
            events.append((start, 2, [0x90, UInt8(note.pitch), UInt8(note.velocity)]))
            events.append((max(start + 1, tick(note.start + note.length)), 0, [0x80, UInt8(note.pitch), 0]))
        }
        for control in controls {
            events.append((tick(control.start), 1, [0xB0, UInt8(control.controller), UInt8(control.value)]))
        }
        events.sort { ($0.tick, $0.order) < ($1.tick, $1.order) }

        let title = Array(name.utf8)
        var track: [UInt8] = [0, 0xFF, 0x03] + Self.variableLength(title.count) + title
        var last = 0
        for event in events {
            track += Self.variableLength(event.tick - last) + event.bytes
            last = event.tick
        }
        track += [0, 0xFF, 0x2F, 0]
        func big(_ value: Int, _ bytes: Int) -> [UInt8] {
            (0..<bytes).reversed().map { UInt8(value >> ($0 * 8) & 0xFF) }
        }
        return Data(Array("MThd".utf8) + big(6, 4) + big(0, 2) + big(1, 2) + big(Self.ticksPerBeat, 2)
            + Array("MTrk".utf8) + big(track.count, 4) + track)
    }

    static func variableLength(_ value: Int) -> [UInt8] {
        var bytes = [UInt8(value & 0x7F)], rest = value >> 7
        while rest > 0 {
            bytes.insert(UInt8(rest & 0x7F) | 0x80, at: 0)
            rest >>= 7
        }
        return bytes
    }
}
