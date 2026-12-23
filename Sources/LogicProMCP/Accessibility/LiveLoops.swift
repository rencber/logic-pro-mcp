import ApplicationServices
import Foundation

/// The cells of Logic's Live Loops grid.
enum LiveLoops {
    struct Cell: Equatable {
        let scene: Int, track: Int
        let name: String, state: String
        var isEmpty: Bool { state.hasPrefix("empty") }
        var isQueued: Bool { state.contains("Queued") }
        var line: String { "scene \(scene)  track \(track)  \"\(name)\"  \(state)" }
    }

    static func fail(_ message: String) -> EventList.Failure { EventList.Failure(message: message) }

    /// "scene 3 track 1", counted from 1, as (3, 0): the server counts tracks from 0.
    static func place(_ description: String) -> (scene: Int, track: Int)? {
        guard let match = description.wholeMatch(of: /scene (\d+) track (\d+)/),
              let scene = Int(match.1), let track = Int(match.2), track > 0 else { return nil }
        return (scene, track - 1)
    }

    private static func area(_ name: String) -> AXUIElement? {
        AXLogicProElements.mainWindow().flatMap(AXLogicProElements.tracksPart)
            .flatMap { AXHelpers.findDescendant(of: $0, role: "AXLayoutArea", description: name) }
    }

    /// Shows the grid, which has to be on screen to be used.
    static func show() async throws {
        guard area("Live Loops Grid") == nil else { return }
        guard let tracks = AXLogicProElements.mainWindow().flatMap(AXLogicProElements.tracksPart),
              let button = AXHelpers.findAllDescendants(of: tracks, role: kAXCheckBoxRole, maxDepth: 6).first(where: {
                  (AXHelpers.getAttribute($0, kAXHelpAttribute) ?? "").contains("Show/Hide Live Loops Grid")
              }) else { throw fail("Cannot find Logic's Live Loops button. Turn on Enable Complete Features in Logic's settings") }
        AXHelpers.performAction(button, kAXPressAction)
        guard await FilePanel.wait(3, { area("Live Loops Grid") }) != nil else { throw fail("Logic did not show the Live Loops grid") }
    }

    private static func elements() -> [(element: AXUIElement, cell: Cell)] {
        guard let grid = area("Live Loops Grid") else { return [] }
        return AXHelpers.getChildren(grid).compactMap { element in
            guard let place = place(AXHelpers.getDescription(element) ?? "") else { return nil }
            let state: String = AXHelpers.getAttribute(element, kAXValueDescriptionAttribute) ?? ""
            return (element, Cell(scene: place.scene, track: place.track, name: AXHelpers.getTitle(element) ?? "", state: state))
        }
    }

    static func cells() -> [Cell] { elements().map(\.cell) }

    static func list() -> String {
        let used = cells().filter { !$0.isEmpty }.sorted { ($0.scene, $0.track) < ($1.scene, $1.track) }
        return used.isEmpty ? "The Live Loops grid is empty" : used.map(\.line).joined(separator: "\n")
    }

    private static func cell(scene: Int, track: Int, filled: Bool) throws -> (element: AXUIElement, cell: Cell) {
        guard let found = elements().first(where: { $0.cell.scene == scene && $0.cell.track == track }) else {
            throw fail("The grid has no scene \(scene) on track \(track)")
        }
        guard found.cell.isEmpty != filled else {
            throw fail(filled ? "Scene \(scene) on track \(track) is empty. The grid has:\n\(list())" : "Scene \(scene) on track \(track) already holds \"\(found.cell.name)\"")
        }
        return found
    }

    /// Picks an entry of a cell's own menu.
    private static func choose(_ path: [String], on element: AXUIElement) async throws {
        guard await ProcessUtils.ensureLogicFrontmost(), await AXLogicProElements.focusMainWindow() else {
            throw fail("Could not bring Logic to the front")
        }
        if let failure = await PopUpMenu.choose(from: element, opening: kAXShowMenuAction, path: path) { throw fail(failure) }
    }

    static func launch(scene: Int, track: Int) async throws -> String {
        try await show()
        let found = try cell(scene: scene, track: track, filled: true)
        try await choose(["Queue Cell Playback"], on: found.element)
        return "Launched \"\(found.cell.name)\" (scene \(scene), track \(track))"
    }

    private static func trigger(_ scene: Int) -> AXUIElement? {
        area("Live Loops Scene Trigger").flatMap { triggers in
            AXHelpers.getChildren(triggers).first { AXHelpers.getDescription($0) == "scene \(scene)" }
        }
    }

    static func launch(scene: Int) async throws -> String {
        try await show()
        let names = cells().filter { $0.scene == scene && !$0.isEmpty }.map { "\"\($0.name)\"" }
        guard !names.isEmpty else { throw fail("Scene \(scene) is empty. The grid has:\n\(list())") }
        guard let trigger = trigger(scene), AXHelpers.performAction(trigger, kAXPressAction) else { throw fail("Could not press the trigger of scene \(scene)") }
        return "Launched scene \(scene): " + names.joined(separator: ", ")
    }

    /// The buttons between the grid and the Tracks area, for tracks whose regions are off.
    private static func silentTracks() -> [AXUIElement] {
        area("Live Loops Divider").map(AXHelpers.getChildren)?.filter {
            AXHelpers.getAttribute($0, kAXValueDescriptionAttribute) == "activate track"
        } ?? []
    }

    static func stop() async throws -> String {
        try await show()
        guard let tracks = AXLogicProElements.mainWindow().flatMap(AXLogicProElements.tracksPart),
              let button = AXHelpers.findDescendant(of: tracks, role: kAXButtonRole, description: "Grid Stop") else {
            throw fail("Cannot find the Grid Stop button")
        }
        // The first press stops the cells but queues them for the next start of playback, the second lets go of them.
        for _ in 0..<2 {
            guard AXHelpers.performAction(button, kAXPressAction) else { throw fail("Could not press Grid Stop") }
            try await Task.sleep(for: .milliseconds(500))
        }
        // Without anything to stop, it is the other way round.
        for _ in 0..<2 where cells().contains(where: \.isQueued) {
            AXHelpers.performAction(button, kAXPressAction)
            try await Task.sleep(for: .milliseconds(500))
        }
        guard !cells().contains(where: \.isQueued) else { throw fail("Some cells are still queued:\n\(list())") }
        // A track that played a cell keeps its regions silent until it is given back to the Tracks area.
        let silent = silentTracks()
        for track in silent { AXHelpers.performAction(track, kAXPressAction) }
        guard await FilePanel.wait(3, { silentTracks().isEmpty ? true : nil }) == true else {
            throw fail("The cells stopped, but the regions of \(silentTracks().count) tracks are still silent. Press the button between the grid and the Tracks area")
        }
        return "Stopped the cells. All tracks play their regions again. The project itself keeps running if it was"
    }

    static func delete(scene: Int, track: Int) async throws -> String {
        try await show()
        let found = try cell(scene: scene, track: track, filled: true)
        let expected = cells().map { $0.scene == scene && $0.track == track ? "" : $0.name }
        try await choose(["Edit", "Delete"], on: found.element)
        let done = await FilePanel.wait(3) { () -> Bool? in
            if FilePanel.dialogText() != nil { return false }
            return cells().map(\.name) == expected ? true : nil
        }
        if let text = FilePanel.dialogText() { throw fail("Logic is asking: \"\(text)\". Answer it in Logic") }
        guard done == true else { throw fail("The grid is not as expected after deleting. It has:\n\(list())") }
        return "Deleted \"\(found.cell.name)\" from scene \(scene) on track \(track)"
    }

    /// Copies one region into the grid. Logic picks the scene; the result says which one it took.
    static func add(_ target: EventEditor.RegionTarget, press: @Sendable ([String]) async -> String?) async throws -> String {
        try await show()
        let region = try await EventEditor.pick(target).region
        let before = cells()
        // Logic changes the wording with what is selected.
        let titles = ["Copy to Live Loops Scene", "Copy Region Selection to Live Loops Scene"]
        guard let title = titles.first(where: { AXLogicProElements.menuItem(path: ["Edit", $0]) != nil }) else {
            throw fail("Logic does not offer Edit > \(titles[0])")
        }
        if let failure = await press(["Edit", title]) { throw fail(failure) }
        let changed = await FilePanel.wait(4) { () -> [Cell]? in
            if FilePanel.dialogText() != nil { return [] }
            let now = cells().filter { cell in
                !cell.isEmpty && !before.contains { $0.scene == cell.scene && $0.track == cell.track && $0.name == cell.name }
            }
            return now.isEmpty ? nil : now
        }
        if let text = FilePanel.dialogText() { throw fail("Logic is asking: \"\(text)\". Answer it in Logic") }
        guard let changed, changed.count == 1 else { throw fail("Logic did not add exactly one cell. The grid has:\n\(list())") }
        for old in before where !old.isEmpty && !cells().contains(where: { $0.scene == old.scene && $0.track == old.track && $0.name == old.name }) {
            throw fail("Logic replaced \"\(old.name)\" in scene \(old.scene); use undo")
        }
        return "Copied \"\(region.name)\" to scene \(changed[0].scene) on track \(changed[0].track). The region is still in the Tracks area"
    }

    /// Copies what a scene plays to the playhead in the Tracks area.
    static func place(scene: Int, bar: Int) async throws -> String {
        try await show()
        let used = cells().filter { $0.scene == scene && !$0.isEmpty }
        guard !used.isEmpty, let trigger = trigger(scene) else {
            throw fail("Scene \(scene) is empty. The grid has:\n\(list())")
        }
        let before = try await EventEditor.listRegions()
        for cell in used where try await EventEditor.hasRegion(on: cell.track, bar: bar) {
            throw fail("Track \(cell.track) already has a region at bar \(bar)")
        }
        try await choose(["Copy Scene to Playhead"], on: trigger)
        try await Task.sleep(for: .milliseconds(500))
        if let text = FilePanel.dialogText() { throw fail("Logic is asking: \"\(text)\". Answer it in Logic") }
        let now = try await EventEditor.listRegions()
        guard now != before else { throw fail("Logic did not copy the scene") }
        return "Copied scene \(scene) to bar \(bar). The project has now:\n\(now)"
    }
}
