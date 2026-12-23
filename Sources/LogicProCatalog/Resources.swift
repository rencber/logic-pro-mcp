import MCP

/// Registers MCP resources for zero-cost state reads.
/// Resources are URI-addressable data pulled on demand — they don't appear in the tool list.
public enum ResourceProvider {
    public static let resources: [Resource] = [
        Resource(
            name: "Transport State",
            uri: "logic://transport/state",
            description: "Current transport state: playing, recording, tempo, position, cycle, metronome",
            mimeType: "application/json"
        ),
        Resource(
            name: "Tracks",
            uri: "logic://tracks",
            description: "All tracks: name, type, volume (dB), pan, mute/solo/arm, color, stack membership. type is unknown until the track's channel strip has been visible (Mixer open, or track selected with the Inspector open)",
            mimeType: "application/json"
        ),
        Resource(
            name: "Mixer",
            uri: "logic://mixer",
            description: "All channel strips: volume, pan, output, plug-ins. While the Mixer is closed, tracks only, from the track headers",
            mimeType: "application/json"
        ),
        Resource(
            name: "Project Info",
            uri: "logic://project/info",
            description: "Project name, tempo, time signature, track count",
            mimeType: "application/json"
        ),
        Resource(
            name: "MIDI Ports",
            uri: "logic://midi/ports",
            description: "Available MIDI ports (system + virtual)",
            mimeType: "application/json"
        ),
        Resource(
            name: "System Health",
            uri: "logic://system/health",
            description: "Channel status, cache freshness, permission state",
            mimeType: "application/json"
        ),
    ]

    public static let templates: [Resource.Template] = [
        Resource.Template(
            uriTemplate: "logic://tracks/{index}",
            name: "Track Detail",
            description: "Single track detail by index (including automation mode)",
            mimeType: "application/json"
        ),
    ]
}
