import ApplicationServices
import Foundation

/// Warps audio with Logic's Flex Time: turns it on for the track and moves a region's hits onto
/// the grid with the region's Quantize setting.
enum FlexTime {
    struct Request: Codable, Equatable {
        var region: EventEditor.RegionTarget
        /// "Automatic", "Slicing", "Rhythmic", "Monophonic", "Polyphonic", "Speed", "Tempophone", "Pitch" or "off".
        var mode: String?
        /// "1/16", "1/8 Triplet", "1/16 Swing C" or "off".
        var quantize: String?
        /// Let the region follow the project's tempo by the tempo Logic hears in the file. Off unless
        /// asked for: when Logic mishears it, hits land between the beats.
        var followTempo: Bool?
        /// Stretch the region to the nearest bar.
        var fitToBar: Bool?
    }

    /// Logic calls the plain values "1/16 Note" and the triplets "1/8 Triplet (1/12)".
    static func isGrid(_ title: String, _ wanted: String) -> Bool {
        func plain(_ text: String) -> String { text.lowercased().replacing(/\s*\(.*\)$/, with: "").trimmingCharacters(in: .whitespaces) }
        return plain(title) == plain(wanted) || plain(title) == plain(wanted) + " note"
    }

    /// Logic calls the modes "Flex Time - Slicing", "Flex Time - Speed (FX)", "Flex Pitch" and "Off".
    static func isMode(_ title: String, _ wanted: String) -> Bool {
        title.lowercased().replacing(/\s*\(fx\)$/, with: "").split(separator: " ").last.map(String.init) == wanted.lowercased()
    }

    private static func fail(_ message: String) -> EventList.Failure { EventList.Failure(message: message) }

    /// `pressMenu` picks an entry of Logic's Edit menu with the Tracks area in focus.
    static func warp(_ request: Request, pressMenu: @Sendable ([String]) async -> String?) async throws -> String {
        let (before, name) = try await EventEditor.pick(request.region)
        guard let track = Int(before.track).map({ $0 - 1 }) else { throw fail("Cannot tell which track the region is on") }
        var report: [String] = []

        if request.fitToBar == true {
            let path = ["Edit", "Time Stretch", "Time Stretch Region Length to Nearest Bar"]
            if let failure = await pressMenu(path) { throw fail(failure) }
            var length = before.length
            for _ in 0..<10 where length == before.length {
                try await Task.sleep(for: .milliseconds(500))
                if let text = FilePanel.dialogText() { throw fail("Logic asks: \(text)") }
                length = try await EventEditor.find(on: track, at: before.position)?.length ?? length
            }
            let parts = EventList.segments(length, fill: 0) ?? []
            guard parts.count == 4, parts.dropFirst().allSatisfy({ $0 == 0 }) else {
                throw fail("Logic did not stretch \(name) to a bar; its length is \(length)")
            }
            report.append(length == before.length ? "Already \(length) long" : "Length \(before.length) -> \(length)")
            _ = try await EventEditor.pick(.init(name: nil, track: track, position: before.position))
        }

        if request.mode != nil || request.quantize != nil {
            report.append("Flex Mode of the whole track: " + (try await setMode(request.mode, track: track)))
        }
        if request.mode?.lowercased() != "off", request.mode != nil || request.quantize != nil || request.followTempo != nil {
            report.append("Smart Tempo: " + (try await followTempo(request.followTempo ?? false, name: name)))
        }
        if let wanted = request.quantize {
            report.append("Quantize: " + (try await quantize(wanted, name: name)))
        }
        if let after = try await EventEditor.find(on: track, at: before.position), after.length != before.length, request.fitToBar != true {
            report.append("its length changed from \(before.length) to \(after.length)")
        }
        return "\(name) on track \(track) at \(before.position): " + report.joined(separator: "; ")
    }

    /// The Inspector's region and track sections, a flat list of headings and settings.
    private static func settings() throws -> () -> [AXUIElement] {
        guard let window = AXLogicProElements.mainWindow(), let inspector = AXHelpers.getChildren(window).first(where: {
            AXHelpers.getRole($0) == kAXGroupRole && AXHelpers.getDescription($0) == "Inspector"
        }) else { throw fail("Open the Inspector in Logic (press I) and try again") }
        return { AXHelpers.findAllDescendants(of: inspector, role: kAXScrollAreaRole, maxDepth: 5).first.map(AXHelpers.getChildren) ?? [] }
    }

    /// Opens a section by its heading. The heading names the region or track, so this also makes
    /// sure the settings under it are the right ones.
    private static func expand(_ title: String, in area: () -> [AXUIElement]) async throws {
        func heading() -> AXUIElement? {
            area().first { AXHelpers.getRole($0) == kAXButtonRole && AXHelpers.getDescription($0) == title }
        }
        func isOpen() -> Bool { heading().flatMap { AXHelpers.getValue($0) as? String } == "Expanded" }
        guard await FilePanel.wait(3, heading) != nil else { throw fail("Logic's Inspector does not show \"\(title)\", so nothing was changed") }
        for _ in 0..<3 where !isOpen() {
            guard let button = heading() else { continue }
            AXHelpers.performAction(AXHelpers.findChild(of: button, role: kAXButtonRole) ?? button, kAXPressAction)
            _ = await FilePanel.wait(1.5) { isOpen() ? true : nil }
        }
        guard isOpen() else { throw fail("Logic did not open \"\(title)\" in the Inspector") }
    }

    /// Without a mode, Flex is only turned on when it is off. Returns what Logic shows then.
    private static func setMode(_ wanted: String?, track: Int) async throws -> String {
        let headers = AXLogicProElements.allTrackHeaders()
        guard headers.indices.contains(track) else { throw fail("There is no track \(track)") }
        let name = AXValueExtractors.extractTrackState(from: headers[track], index: track).name
        func focus() -> Bool {
            AXHelpers.findChild(of: headers[track], role: kAXRadioButtonRole, description: "Has Focus")
                .flatMap { AXHelpers.getValue($0) as? NSNumber }?.boolValue ?? false
        }
        guard await FilePanel.wait(2, { focus() ? true : nil }) == true else { throw fail("Logic did not go to track \(track)") }
        let area = try settings()
        try await expand("Track, \(name)", in: area)
        func popup() -> AXUIElement? {
            area().first { AXHelpers.getRole($0) == kAXPopUpButtonRole && AXHelpers.getDescription($0) == "Flex Mode" }
        }
        func shown() -> String { popup().flatMap { AXHelpers.getValue($0) as? String } ?? "" }
        guard let button = await FilePanel.wait(2, popup) else { throw fail("Track \(track) has no Flex Mode, so it is not an audio track") }
        if wanted == nil, !isMode(shown(), "off") { return shown() }
        let wanted = wanted ?? "Automatic"
        if isMode(shown(), wanted) { return shown() }
        if let failure = await PopUpMenu.choose(from: button, wanted: wanted, matches: { isMode($0, wanted) }) { throw fail(failure) }
        // "Automatic" shows the mode Logic found to fit.
        let automatic = wanted.lowercased() == "automatic"
        guard await FilePanel.wait(20, { isMode(shown(), wanted) || (automatic && !isMode(shown(), "off")) ? true : nil }) == true else {
            throw fail("Flex Mode reads \(shown()), not \(wanted)" + (FilePanel.dialogText().map { ". Logic asks: \($0)" } ?? ""))
        }
        return shown()
    }

    private static func followTempo(_ on: Bool, name: String) async throws -> String {
        let area = try settings()
        try await expand("Region, \(name)", in: area)
        try await expand("General", in: area)
        func popup() -> AXUIElement? {
            area().first { AXHelpers.getRole($0) == kAXPopUpButtonRole && AXHelpers.getDescription($0) == "Smart Tempo" }
        }
        func shown() -> String { popup().flatMap { AXHelpers.getValue($0) as? String } ?? "" }
        guard let button = await FilePanel.wait(2, popup) else { throw fail("Cannot find the region's Smart Tempo setting") }
        let wanted = on ? "On" : "Off"
        // The menu says "Off (Ignore File Tempo)"; "On + Align Bars" is another setting.
        func fits(_ title: String) -> Bool { on ? title == "On" : title.hasPrefix("Off") }
        if fits(shown()) { return wanted }
        if let failure = await PopUpMenu.choose(from: button, wanted: wanted, matches: fits) { throw fail(failure) }
        guard await FilePanel.wait(10, { fits(shown()) ? true : nil }) == true else {
            throw fail("Smart Tempo reads \(shown()), not \(wanted)" + (FilePanel.dialogText().map { ". Logic asks: \($0)" } ?? ""))
        }
        return wanted
    }

    private static func quantize(_ wanted: String, name: String) async throws -> String {
        let area = try settings()
        try await expand("Region, \(name)", in: area)
        try await expand("Quantize", in: area)
        func button() -> AXUIElement? {
            area().lazy.filter { AXHelpers.getRole($0) == kAXGroupRole }.compactMap { group in
                AXHelpers.getChildren(group).first {
                    AXHelpers.getRole($0) == kAXPopUpButtonRole && (AXHelpers.getDescription($0) ?? "").hasPrefix("Quantize,")
                }
            }.first
        }
        func shown() -> String { button().flatMap(AXHelpers.getDescription).map { String($0.dropFirst("Quantize, ".count)) } ?? "" }
        if isGrid(shown(), wanted) { return shown() }
        guard let popup = await FilePanel.wait(2, button) else { throw fail("Cannot find the region's Quantize menu") }
        if let failure = await PopUpMenu.choose(from: popup, wanted: wanted, matches: { isGrid($0, wanted) }) { throw fail(failure) }
        guard await FilePanel.wait(5, { isGrid(shown(), wanted) ? true : nil }) == true else {
            throw fail("Quantize reads \(shown()), not \(wanted)" + (FilePanel.dialogText().map { ". Logic asks: \($0)" } ?? ""))
        }
        return shown()
    }
}
