import Foundation

/// Transport state from Logic Pro.
struct TransportState: Sendable, Codable {
    var isPlaying: Bool = false
    var isRecording: Bool = false
    var isPaused: Bool = false
    var isCycleEnabled: Bool = false
    var isMetronomeEnabled: Bool = false
    // The values below are nil when Logic's control bar does not show them, so a
    // default is never reported as if it had been read.
    var tempo: Double?
    /// Bar.Beat, plus .Division.Tick when the LCD shows them.
    var position: String?
    var timePosition: String?
    var timeSignature: String?
    var sampleRate: Int?
    var lastUpdated: Date = .distantPast
}

/// Track types in Logic Pro.
enum TrackType: String, Sendable, Codable {
    case audio
    case softwareInstrument = "software_instrument"
    case drummer
    case externalMIDI = "external_midi"
    case aux
    case bus
    case master
    case unknown
}

/// A single track's state.
struct TrackState: Sendable, Codable, Identifiable {
    let id: Int          // 0-based index
    var name: String
    var type: TrackType
    var isMuted: Bool = false
    var isSoloed: Bool = false
    /// The Record Enable button. Logic also arms the selected instrument track by
    /// itself (red R in the header) but reports that button as off to Accessibility.
    var isArmed: Bool = false
    var isSelected: Bool = false
    /// dB, 0 = unity, -144 = silent. Nil when the track header shows no fader.
    var volume: Double?
    /// -1.0 (L) to 1.0 (R). Nil when the track header shows no pan knob.
    var pan: Double?
    /// Palette position (1-96) this server last assigned. Logic does
    /// not expose track color to Accessibility, so nil means "not set by us".
    var color: Int?
    /// True for a track stack's main track (folder or summing).
    var isStack: Bool = false
    /// Logic's own track number. A closed stack hides its tracks, which shows
    /// up as a gap in these numbers right after the stack.
    var number: Int?
}

/// Mixer channel strip state (extends track with routing info).
struct ChannelStripState: Sendable, Codable {
    var trackIndex: Int
    /// Strip name as shown in the mixer ("Basic", "Aux 1", "Stereo Out"...).
    /// The mixer includes aux, output and master strips, so trackIndex is a
    /// position in the mixer, not an index into the track list.
    var name: String?
    /// 0.0-1.0 across the fader's travel, the unit logic_mixer set_volume takes.
    /// Nil when the strip shows no fader.
    var volume: Double?
    /// Logic's own readout of the fader, e.g. "-3.0 dB" or "-inf dB".
    var volumeDb: String?
    /// -1.0 (hard left) to 1.0 (hard right), the unit logic_mixer set_pan takes.
    /// Nil when the strip has no pan control (Master).
    var pan: Double?
    /// Where the values were read: "mixer", or while the Mixer is closed
    /// "inspector" (selected track) and "track_header" (other tracks, level and pan
    /// only). Aux and output strips are listed only while the Mixer is open.
    var source: String = "mixer"
    /// Nil: this server does not read sends.
    var sends: [SendState]?
    var input: String?
    var output: String?
    var eqEnabled: Bool?
    /// Inserted instrument and audio plug-ins, top to bottom. Nil when not readable.
    var plugins: [PluginSlotState]?
}

/// A send on a channel strip.
struct SendState: Sendable, Codable {
    var index: Int
    var destination: String
    var level: Double
    var isPreFader: Bool
}

/// A plugin slot.
struct PluginSlotState: Sendable, Codable {
    var index: Int
    var name: String
    var isBypassed: Bool
}

/// Region info.
struct RegionState: Sendable, Codable, Identifiable {
    let id: String
    var name: String
    var trackIndex: Int
    var startPosition: String   // Bar.Beat
    var endPosition: String
    var length: String
    var isSelected: Bool = false
    var isLooped: Bool = false
}

/// Marker info.
struct MarkerState: Sendable, Codable, Identifiable {
    let id: Int
    var name: String
    var position: String
}

/// Automation mode.
enum AutomationMode: String, Sendable, Codable {
    case off
    case read
    case touch
    case latch
    case write
}

/// Project-level info.
struct ProjectInfo: Sendable, Codable {
    var name: String = ""
    // Nil when not readable; Logic shows sample rate and bit depth only in its settings.
    var sampleRate: Int?
    var bitDepth: Int?
    var tempo: Double?
    var timeSignature: String?
    var trackCount: Int = 0
    var filePath: String?
    var lastUpdated: Date = .distantPast
}
