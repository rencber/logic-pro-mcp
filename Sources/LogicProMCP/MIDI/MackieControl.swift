import CoreMIDI
import Foundation
import notify

/// What a Mackie Control shows: its two-line display, lights, knob rings, faders and time display.
struct MackieState: Sendable {
    private(set) var display = [UInt8](repeating: 0x20, count: 112)
    private(set) var lights: Set<UInt8> = []
    private(set) var rings = [UInt8](repeating: 0, count: 8)
    private(set) var faders = [Int](repeating: 0, count: 9)
    private(set) var time = [UInt8](repeating: 0x20, count: 10)
    /// The two-digit assignment display, left digit first. Its last dot is lit while the knobs
    /// belong to one plug-in instead of one per track.
    private(set) var assignment: [UInt8] = [0x20, 0x20]
    /// The last "Page 2/63" Logic showed after a page change.
    private(set) var page: Page?
    private(set) var messages = 0
    /// The highest meter level of each strip since `forgetPeaks`: 0 is silence, 12 full scale, 14 clipping.
    private(set) var peaks = [Int](repeating: 0, count: 8)

    struct Page: Equatable, Sendable { let number: Int, count: Int }

    var showsOnePlugin: Bool { assignment[1] & 0x40 != 0 }
    /// The insert or send slot in the assignment display, which reads "P1" or "S1".
    var slot: Int? {
        let digit = Int(assignment[1] & 0x3F) - 0x30
        return [0x10, 0x13].contains(assignment[0] & 0x3F) && (1...9).contains(digit) ? digit : nil
    }
    /// Bar, beat, division and tick, when the time display is set to beats.
    var position: [Int]? {
        guard lights.contains(0x72) else { return nil }
        let text = time.map { Character(UnicodeScalar($0)) }
        let fields = [0..<3, 3..<5, 5..<7, 7..<10].map {
            Int(String(text[$0]).trimmingCharacters(in: .whitespaces))
        }
        return fields.contains(nil) ? nil : fields.compactMap { $0 }
    }

    func sameDisplay(as other: MackieState) -> Bool { display == other.display }

    mutating func forgetPage() { page = nil }
    mutating func forgetPeaks() { peaks = [Int](repeating: 0, count: 8) }

    static func page(in text: String) -> Page? {
        guard let match = text.firstMatch(of: /Page (\d+)\/(\d+)/),
              let number = Int(match.1), let count = Int(match.2) else { return nil }
        return Page(number: number, count: count)
    }

    /// The full name and value Logic pops up over the short ones when a fader is touched.
    /// The popup covers a run of cells around the fader's own; those are the ones that changed.
    static func popup(before: MackieState, after: MackieState, cell: Int) -> (name: String, value: String) {
        func read(_ line: Int) -> String {
            func changed(_ index: Int) -> Bool {
                let range = (line + index * 7)..<(line + index * 7 + 7)
                return before.display[range] != after.display[range]
            }
            var low = cell, high = cell
            while low > 0, changed(low - 1) { low -= 1 }
            while high < 7, changed(high + 1) { high += 1 }
            return text(after.display[(line + low * 7)..<(line + high * 7 + 7)])
                .split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        }
        return (read(0), read(56))
    }

    /// Eight 7-character cells of the upper (0) or lower (1) line.
    func cells(_ line: Int) -> [String] {
        (0..<8).map { index in
            let start = line * 56 + index * 7
            return Self.text(display[start..<(start + 7)]).trimmingCharacters(in: .whitespaces)
        }
    }

    /// A whole line, unsplit, for messages that run across the cells.
    func line(_ line: Int) -> String {
        Self.text(display[(line * 56)..<(line * 56 + 56)]).trimmingCharacters(in: .whitespaces)
    }

    private static func text(_ bytes: ArraySlice<UInt8>) -> String {
        String(bytes.map { (0x20...0x7E).contains($0) ? Character(UnicodeScalar($0)) : " " })
    }

    /// Whether a message can be Logic's answer to a button. While a project plays, the time, the
    /// meters, the beat light and automated faders and rings never stop sending, and while a track is
    /// soloed the mute lights of the others blink.
    static func isAnswer(_ message: [UInt8]) -> Bool {
        guard let status = message.first else { return false }
        return switch status {
        case 0xF0: true
        case 0x80, 0x90: message.count > 1 && (0x18..<0x71).contains(message[1])
        case 0xB0: message.count > 1 && (0x4A...0x4B).contains(message[1])
        default: false
        }
    }

    /// Applies one complete MIDI message.
    mutating func apply(_ message: [UInt8]) {
        guard let status = message.first else { return }
        if Self.isAnswer(message) { messages += 1 }
        switch status {
        case 0xF0:
            guard message.count > 7, Array(message[1...3]) == [0x00, 0x00, 0x66], message[5] == 0x12 else { return }
            for (index, byte) in message[7...].enumerated() where byte < 0x80 {
                let position = Int(message[6]) + index
                if position < display.count { display[position] = byte }
            }
            if let shown = Self.page(in: line(0)) { page = shown }
        case 0x90 where message.count == 3:
            if message[2] == 0 { lights.remove(message[1]) } else { lights.insert(message[1]) }
        case 0x80 where message.count == 3:
            lights.remove(message[1])
        case 0xB0 where message.count == 3:
            if (0x30...0x37).contains(message[1]) { rings[Int(message[1]) - 0x30] = message[2] }
            if (0x4A...0x4B).contains(message[1]) { assignment[0x4B - Int(message[1])] = message[2] }
            if (0x40...0x49).contains(message[1]) {
                // The rightmost digit comes first. Bit 6 is the decimal point.
                let code = message[2] & 0x3F
                // 0x40-0x49 are the time display, 0x4A and 0x4B the assignment display.
                time[9 - Int(message[1] - 0x40)] = code < 0x20 ? code + 0x40 : code
            }
        case 0xD0 where message.count == 2:
            let strip = Int(message[1] >> 4), level = Int(message[1] & 0x0F)
            // 15 turns the clipping light off again.
            if strip < 8, level < 15 { peaks[strip] = max(peaks[strip], level) }
        case 0xE0...0xE8 where message.count == 3:
            faders[Int(status & 0x0F)] = Int(message[2]) << 7 | Int(message[1])
        default:
            break
        }
    }
}

/// Splits a MIDI byte stream into complete messages, including SysEx sent over several packets.
struct MIDIMessageSplitter {
    private var pending: [UInt8] = []

    mutating func feed(_ bytes: [UInt8]) -> [[UInt8]] {
        var messages: [[UInt8]] = []
        for byte in bytes {
            if byte >= 0xF8 { continue } // Clock and active sensing can sit inside any message.
            if byte == 0xF7 {
                if pending.first == 0xF0 { messages.append(pending + [byte]) }
                pending = []
                continue
            }
            if byte >= 0x80 {
                pending = [byte]
                continue
            }
            guard let status = pending.first else { continue }
            pending.append(byte)
            guard status < 0xF0 else { continue }
            let length = (0xC0...0xDF).contains(status) ? 2 : 3
            if pending.count == length {
                messages.append(pending)
                pending = [status] // Running status.
            }
        }
        return messages
    }
}

/// A virtual Mackie Control. Logic treats it as a hardware control surface and talks both ways,
/// so it works in the background, with no window, mouse or keyboard focus.
final class MackieControl: @unchecked Sendable {
    static let portName = "LogicProMCP Mackie Control"
    private static let releaseNote = "com.logicpromcp.mackie.release"
    private static let sourceID: MIDIUniqueID = 0x4C50_4D31
    private static let destinationID: MIDIUniqueID = 0x4C50_4D32
    private static let header: [UInt8] = [0xF0, 0x00, 0x00, 0x66, 0x14]

    private let lock = NSLock()
    private var current = MackieState()
    private var splitter = MIDIMessageSplitter()
    private var client: MIDIClientRef = 0
    private var source: MIDIEndpointRef = 0
    private var destination: MIDIEndpointRef = 0
    private var releaseToken: Int32 = 0
    private var asking = false
    var log: (@Sendable ([UInt8]) -> Void)?

    var state: MackieState { lock.withLock { current } }
    func forgetPage() { lock.withLock { current.forgetPage() } }
    func forgetPeaks() { lock.withLock { current.forgetPeaks() } }
    var isOpen: Bool { lock.withLock { source != 0 } }

    /// Creates the ports. Only one server can own them, so another one is asked to let go first.
    func open() async throws {
        if isOpen { return }
        lock.withLock {
            if releaseToken == 0 {
                notify_register_dispatch(Self.releaseNote, &releaseToken, .global()) { [weak self] _ in
                    guard let self, !self.lock.withLock({ self.asking }) else { return }
                    self.close()
                }
            }
        }
        if try create() { return }
        lock.withLock { asking = true }
        notify_post(Self.releaseNote)
        defer { lock.withLock { asking = false } }
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(100))
            if try create() { return }
        }
        throw MIDIEngineError.sourceCreationFailed(kMIDIIDNotUnique)
    }

    private func create() throws -> Bool {
        var newClient: MIDIClientRef = 0, newSource: MIDIEndpointRef = 0, newDestination: MIDIEndpointRef = 0
        var status = MIDIClientCreateWithBlock(Self.portName as CFString, &newClient) { _ in }
        guard status == noErr else { throw MIDIEngineError.clientCreationFailed(status) }
        status = MIDISourceCreate(newClient, Self.portName as CFString, &newSource)
        guard status == noErr else {
            MIDIClientDispose(newClient)
            throw MIDIEngineError.sourceCreationFailed(status)
        }
        // A fixed ID is how Logic finds the same surface again after a restart.
        guard MIDIObjectSetIntegerProperty(newSource, kMIDIPropertyUniqueID, Self.sourceID) == noErr else {
            MIDIClientDispose(newClient)
            return false
        }
        status = MIDIDestinationCreateWithBlock(newClient, Self.portName as CFString, &newDestination) { [weak self] list, _ in
            for packet in list.unsafeSequence() {
                self?.receive(MIDIFeedback.bytes(of: packet))
            }
        }
        guard status == noErr else {
            MIDIClientDispose(newClient)
            throw MIDIEngineError.destinationCreationFailed(status)
        }
        MIDIObjectSetIntegerProperty(newDestination, kMIDIPropertyUniqueID, Self.destinationID)
        lock.withLock { (client, source, destination) = (newClient, newSource, newDestination) }
        return true
    }

    func close() {
        let old = lock.withLock { () -> MIDIClientRef in
            defer { (client, source, destination) = (0, 0, 0); current = MackieState(); splitter = MIDIMessageSplitter() }
            return client
        }
        if old != 0 { MIDIClientDispose(old) }
    }

    private func receive(_ bytes: [UInt8]) {
        let messages = lock.withLock { () -> [[UInt8]] in
            let messages = splitter.feed(bytes)
            messages.forEach { current.apply($0) }
            return messages
        }
        for message in messages {
            log?(message)
            // Logic asks what is connected, then challenges it. Answering lets it find the surface.
            // It also asks for other models. Answering those would register the wrong one.
            guard message.count > 6, Array(message.prefix(5)) == Self.header else { continue }
            let serial = Array("LPMCP01".utf8)
            switch message[5] {
            case 0x00: send(Self.header + [0x01] + serial + [0x01, 0x02, 0x03, 0x04, 0xF7])
            case 0x02: send(Self.header + [0x03] + serial + [0xF7])
            case 0x13: send(Self.header + [0x14] + Array("V3.0 ".utf8) + [0xF7])
            default: break
            }
        }
    }

    @discardableResult
    func send(_ bytes: [UInt8]) -> Bool {
        let port = lock.withLock { source }
        guard port != 0 else { return false }
        let size = MemoryLayout<MIDIPacketList>.size + bytes.count
        let storage = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<MIDIPacketList>.alignment)
        defer { storage.deallocate() }
        let list = storage.bindMemory(to: MIDIPacketList.self, capacity: 1)
        MIDIPacketListAdd(list, size, MIDIPacketListInit(list), 0, bytes.count, bytes)
        return MIDIReceived(port, list) == noErr
    }

    func press(_ note: UInt8, holding modifiers: [UInt8] = []) async {
        for modifier in modifiers { send([0x90, modifier, 0x7F]) }
        send([0x90, note, 0x7F])
        try? await Task.sleep(for: .milliseconds(40))
        send([0x90, note, 0x00])
        for modifier in modifiers { send([0x90, modifier, 0x00]) }
    }

    /// Turns a knob by up to 63 clicks; negative is left.
    func turn(_ knob: Int, by clicks: Int) {
        guard clicks != 0 else { return }
        send([0xB0, 0x10 + UInt8(knob), UInt8(min(abs(clicks), 63)) | (clicks < 0 ? 0x40 : 0)])
    }
}
