import AppKit
import ApplicationServices
import Foundation

/// Logic's Event List: every region, note and automation point as a row whose fields can be read
/// and set through Accessibility, without a mouse and with Logic in the background.
///
/// Logic moves a field one step toward the value it is given, whatever the distance, so setting one
/// means giving it the value until it arrives.
struct EventList {
    struct Failure: Error { let message: String }

    enum Field { case position, status, channel, number, value, length }

    struct Event: Equatable {
        var kind: String
        /// "17.1.1.1": bar, beat, division and tick, as Logic counts them.
        var position: String
        var channel: Int?
        var number: Int?
        var value: Int?
        /// Only notes and regions have one, written like a position: "0.1.0.0" is one beat.
        var length: String?
        /// What the row controls ("Volume", "1 = Modulation").
        var info: String
    }

    struct Region: Equatable {
        var name: String
        /// Numbered from 1, as in the track list.
        var track: String
        var position: String
        var length: String
    }

    let window: AXUIElement
    let root: AXUIElement

    // MARK: - Finding it

    init?(in window: AXUIElement) {
        // In the project window the list sits one or two groups deep; the window's other areas are large.
        func find(_ parent: AXUIElement, _ depth: Int) -> AXUIElement? {
            for child in AXHelpers.getChildren(parent) where AXHelpers.getRole(child) == kAXGroupRole {
                let title = AXHelpers.getDescription(child) ?? ""
                if title == "Event", AXHelpers.findChild(of: child, role: kAXButtonRole, description: "Leave Folder") != nil {
                    return child
                }
                if title.isEmpty, depth > 0, let hit = find(child, depth - 1) { return hit }
            }
            return nil
        }
        guard let root = find(window, 2) else { return nil }
        self.window = window
        self.root = root
    }

    static func windows() -> [AXUIElement] {
        AXLogicProElements.appRoot().flatMap { AXHelpers.getAttribute($0, kAXWindowsAttribute) } ?? []
    }

    static func isAutomation(_ window: AXUIElement) -> Bool {
        (AXHelpers.getTitle(window) ?? "").contains("Track Automation")
    }

    static func close(_ window: AXUIElement) {
        guard let button: AXUIElement = AXHelpers.getAttribute(window, kAXCloseButtonAttribute) else { return }
        AXHelpers.performAction(button, kAXPressAction)
    }

    /// The Event List in the project window, or one opened in a window of its own.
    static func forRegions() async throws -> (list: EventList, opened: Bool) {
        if let main = AXLogicProElements.mainWindow(), let list = EventList(in: main) { return (list, false) }
        func separate() -> EventList? { windows().filter { !isAutomation($0) }.lazy.compactMap(EventList.init(in:)).first }
        if let list = separate() { return (list, false) }
        guard let item = AXLogicProElements.menuItem(path: ["Window", "Open Event List"]),
              AXHelpers.performAction(item, kAXPressAction),
              let list = await FilePanel.wait(5, separate) else {
            throw Failure(message: "Logic did not open its Event List")
        }
        return (list, true)
    }

    /// The Automation Event List of the selected track. Only a key command opens it, so Logic comes
    /// to the front for a moment; whatever was in front before is put back.
    static func forAutomation() async throws -> EventList {
        for window in windows() where isAutomation(window) { close(window) }
        _ = await FilePanel.wait(1) { windows().contains(where: isAutomation) ? nil : true }
        let previous = await MainActor.run { NSWorkspace.shared.frontmostApplication }
        var found: EventList?
        for _ in 0..<2 where found == nil {
            guard await ProcessUtils.ensureLogicFrontmost(), let main = AXLogicProElements.mainWindow() else {
                throw Failure(message: "Could not bring Logic to the front")
            }
            // Keys go to Logic's key window.
            AXHelpers.performAction(main, kAXRaiseAction)
            AXHelpers.setAttribute(main, kAXMainAttribute, kCFBooleanTrue)
            try? await Task.sleep(for: .milliseconds(200))
            guard await FilePanel.type(FilePanel.controlCommandE) else {
                throw Failure(message: "Could not bring Logic to the front")
            }
            found = await FilePanel.wait(2) { windows().filter(isAutomation).lazy.compactMap(EventList.init(in:)).first }
        }
        if let previous, previous.processIdentifier != ProcessUtils.logicProPID() { previous.activate() }
        guard let found else {
            throw Failure(message: "Logic's Automation Event List did not open. Its key command must be Control-Command-E, the default")
        }
        return found
    }

    // MARK: - Reading

    private func label(_ description: String) -> String {
        AXHelpers.findChild(of: root, role: kAXStaticTextRole, description: description)
            .flatMap { AXHelpers.getValue($0) as? String } ?? ""
    }

    /// The name of the region whose events are listed; empty when the list shows the regions.
    var path: String { label("Region Path") }

    /// Logic updates this label with the list: "25 Events".
    var announcedCount: Int? { label("Number of Items").firstMatch(of: /\d+/).flatMap { Int($0.0) } }

    func rows() -> [AXUIElement] {
        guard let table = AXHelpers.findDescendant(of: root, role: kAXTableRole, maxDepth: 4) else { return [] }
        return AXHelpers.getAttribute(table, kAXRowsAttribute) ?? []
    }

    /// "17 1 1 1 " as Logic describes a position, written "17.1.1.1". Logic puts a dot after the
    /// tick ("113.") of an event that lies between two ticks.
    static func dotted(_ description: String?) -> String {
        (description ?? "").split(whereSeparator: { $0 == " " || $0 == "." }).joined(separator: ".")
    }

    /// The four numbers of "17.1.1.1". Missing ones take `fill`, so "17" is the start of bar 17.
    static func segments(_ text: String, fill: Int) -> [Int]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard (1...4).contains(parts.count), parts.allSatisfy({ $0 != nil && $0! >= fill && $0! < 100_000 }) else { return nil }
        return parts.map { $0! } + Array(repeating: fill, count: 4 - parts.count)
    }

    static func dotted(_ segments: [Int]) -> String { segments.map(String.init).joined(separator: ".") }

    /// A note's velocity is the top 7 bits of a 32-bit number.
    static func velocity(_ raw: Double) -> Int { Int(raw / 33_554_432) }

    private static func content(_ row: AXUIElement) -> [AXUIElement?] {
        AXHelpers.getChildren(row).map { AXHelpers.getChildren($0).first }
    }

    private static func number(_ element: AXUIElement?) -> Double? {
        element.flatMap { AXHelpers.getValue($0) as? NSNumber }?.doubleValue
    }

    static func event(_ row: AXUIElement) -> Event? {
        let cells = content(row)
        guard cells.count >= 8, let place = cells[2], let status = cells[3] else { return nil }
        let kind = AXHelpers.getDescription(status) ?? ""
        let last = cells[7].flatMap(AXHelpers.getDescription) ?? ""
        let raw = number(cells[6])
        return Event(
            kind: kind, position: dotted(AXHelpers.getDescription(place)), channel: number(cells[4]).map { Int($0) },
            number: number(cells[5]).map { Int($0) }, value: kind == "Note" ? raw.map(velocity) : raw.map { Int($0) },
            length: kind == "Note" ? dotted(last) : nil, info: kind == "Note" ? "" : last
        )
    }

    static func region(_ row: AXUIElement) -> Region? {
        let cells = content(row).compactMap { $0 }
        guard let name = cells.first(where: { AXHelpers.getRole($0) == kAXTextFieldRole }) else { return nil }
        let places = cells.filter { AXHelpers.getRole($0) == kAXGroupRole }.map { dotted(AXHelpers.getDescription($0)) }
        guard places.count == 2 else { return nil }
        let track = cells.first { AXHelpers.getRole($0) == kAXCellRole }.flatMap(AXHelpers.getDescription) ?? ""
        return Region(name: (AXHelpers.getValue(name) as? String) ?? "", track: track, position: places[0], length: places[1])
    }

    /// Rows and their label change at different moments; both must agree before the list is read.
    private func settled() async {
        _ = await FilePanel.wait(3) { announcedCount == rows().count ? true : nil }
    }

    private func scroll(to place: Double) {
        guard let area = AXHelpers.findDescendant(of: root, role: kAXScrollAreaRole, maxDepth: 3),
              let bar: AXUIElement = AXHelpers.getAttribute(area, kAXVerticalScrollBarAttribute) else { return }
        AXHelpers.setAttribute(bar, kAXValueAttribute, NSNumber(value: place))
    }

    /// Logic only fills in the rows near the visible part of the list. The others have empty cells
    /// until they are scrolled to.
    func reveal(_ row: AXUIElement) async {
        func isEmpty() -> Bool { Self.region(row) == nil && !Self.isFilled(Self.event(row)) }
        guard isEmpty() else { return }
        let all = rows()
        guard all.count > 1, let index = all.firstIndex(where: { CFEqual($0, row) }),
              let area = AXHelpers.findDescendant(of: root, role: kAXScrollAreaRole, maxDepth: 3),
              let bar: AXUIElement = AXHelpers.getAttribute(area, kAXVerticalScrollBarAttribute) else { return }
        let place = Double(index) / Double(all.count - 1)
        // Setting the place the list already has does nothing, so later tries come from elsewhere.
        for offset in [0, -0.2, 0.2, -0.05, 0.05] where isEmpty() {
            if offset != 0 {
                AXHelpers.setAttribute(bar, kAXValueAttribute, NSNumber(value: place > 0.5 ? 0.0 : 1.0))
                try? await Task.sleep(for: .milliseconds(80))
            }
            AXHelpers.setAttribute(bar, kAXValueAttribute, NSNumber(value: min(max(place + offset, 0), 1)))
            _ = await FilePanel.wait(0.5) { isEmpty() ? nil : true }
        }
    }

    /// Logic fills a row in cell by cell. Until then its texts are empty and its numbers are missing or 0.
    static func isFilled(_ event: Event?) -> Bool {
        guard let event, !event.kind.isEmpty, segments(event.position, fill: 1) != nil else { return false }
        return event.channel.map { $0 > 0 } ?? !["Note", "Fader", "Control"].contains(event.kind)
    }

    /// A number that is 0 or missing can be real, or not there yet.
    private static func isCertain(_ event: Event) -> Bool {
        event.channel != nil && event.value != nil && event.value != 0 && event.number != nil && event.number != 0
    }

    func read(_ row: AXUIElement) async -> Event? {
        // Logic can empty a row again while it draws the list, so one gap is not the end of it.
        for _ in 0..<4 {
            await reveal(row)
            if let event = await steadyEvent(row) { return event }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return nil
    }

    private func steadyEvent(_ row: AXUIElement) async -> Event? {
        guard var event = Self.event(row), Self.isFilled(event) else { return nil }
        for _ in 0..<6 where !Self.isCertain(event) {
            try? await Task.sleep(for: .milliseconds(50))
            guard let next = Self.event(row), Self.isFilled(next) else { return nil }
            event = next
        }
        return event
    }

    /// Every event, or a failure: a list with gaps would look like missing notes.
    func events() async throws -> [Event] {
        // Right after a change, Logic can still be filling the list in.
        for _ in 0..<3 {
            if let events = try? await readEvents() { return events }
            try? await Task.sleep(for: .milliseconds(400))
        }
        return try await readEvents()
    }

    private func readEvents() async throws -> [Event] {
        await settled()
        var events: [Event] = []
        for row in rows() {
            guard let event = await read(row) else {
                let cells = Self.content(row).map { $0.flatMap(AXHelpers.getRole) ?? "empty" }.joined(separator: ",")
                throw Failure(message: "Could not read row \(events.count + 1) of the \(rows().count) in the Event List (cells: \(cells))")
            }
            events.append(event)
        }
        // Logic can leave the numbers of a whole page at 0 for a while. A 0 counts once it is read
        // again later, after the list was somewhere else.
        for _ in 0..<2 {
            let doubtful = events.indices.filter { !Self.isCertain(events[$0]) }
            guard !doubtful.isEmpty else { break }
            let all = rows()
            guard all.count == events.count else { break }
            let before = events
            for index in doubtful {
                scroll(to: Double(index) / Double(max(all.count - 1, 1)) > 0.5 ? 0 : 1)
                try? await Task.sleep(for: .milliseconds(80))
                scroll(to: Double(index) / Double(max(all.count - 1, 1)))
                try? await Task.sleep(for: .milliseconds(80))
                guard let again = await read(all[index]) else { throw Failure(message: "Could not read row \(index + 1) of the Event List again") }
                events[index] = again
            }
            if events == before { break }
        }
        guard announcedCount == events.count else {
            throw Failure(message: "The Event List shows \(announcedCount.map(String.init) ?? "no") events but \(events.count) could be read.")
        }
        return events
    }

    func row(where matches: (Event) -> Bool) async -> AXUIElement? {
        for row in rows() {
            if let event = await read(row), matches(event) { return row }
        }
        return nil
    }

    // MARK: - Moving between the regions and their events

    /// Every region in the project, on screen or not.
    func regions() async throws -> [(row: AXUIElement, region: Region)] {
        for _ in 0..<8 where !path.isEmpty {
            guard let up = AXHelpers.findChild(of: root, role: kAXButtonRole, description: "Leave Folder") else { break }
            let before = path
            AXHelpers.performAction(up, kAXPressAction)
            guard await FilePanel.wait(1.5, { path != before ? true : nil }) == true else { break }
        }
        if !path.isEmpty { await leaveCell() }
        guard path.isEmpty else { throw Failure(message: "The Event List did not go back to the regions") }
        await settled()
        var found: [(row: AXUIElement, region: Region)] = []
        for row in rows() {
            await reveal(row)
            guard let region = Self.region(row) else { throw Failure(message: "Could not read region \(found.count + 1) of the project.") }
            found.append((row, region))
        }
        return found
    }

    /// The list has no way up from a Live Loops cell. It follows the Tracks area once regions are selected there.
    private func leaveCell() async {
        guard let area = AXLogicProElements.mainWindow().flatMap(AXLogicProElements.tracksPart)
                .flatMap({ AXHelpers.findDescendant(of: $0, role: kAXGroupRole, description: "Tracks contents") }),
              await ProcessUtils.ensureLogicFrontmost(), await AXLogicProElements.focusMainWindow() else { return }
        AXHelpers.setAttribute(area, kAXFocusedAttribute, kCFBooleanTrue)
        try? await Task.sleep(for: .milliseconds(300))
        for command in ["All", "Deselect All"] {
            guard let item = AXLogicProElements.menuItem(path: ["Edit", "Select", command]) else { return }
            AXHelpers.performAction(item, kAXPressAction)
            _ = await FilePanel.wait(1.5) { path.isEmpty ? true : nil }
        }
    }

    /// Shows the events of one region. Selecting its row is enough, but Logic only follows a change.
    func enter(_ row: AXUIElement) async throws {
        for _ in 0..<3 {
            if AXHelpers.getAttribute(row, kAXSelectedAttribute) == true {
                AXHelpers.setAttribute(row, kAXSelectedAttribute, kCFBooleanFalse)
                try? await Task.sleep(for: .milliseconds(200))
            }
            AXHelpers.setAttribute(row, kAXSelectedAttribute, kCFBooleanTrue)
            if await FilePanel.wait(1.5, { path.isEmpty ? nil : true }) == true {
                await settled()
                return
            }
        }
        throw Failure(message: "The Event List did not open the region")
    }

    /// Selects a region and nothing else. The list then shows a MIDI region's events; an audio
    /// region has none, so its row just stays selected.
    func pick(_ row: AXUIElement) async throws {
        guard let index = rows().firstIndex(where: { CFEqual($0, row) }) else { throw Failure(message: "The region is no longer in the list") }
        // Logic can rebuild the list when the selection changes, so the row is looked up every time.
        func isPicked() -> Bool {
            let all = rows()
            return !path.isEmpty || (all.indices.contains(index) && isSelected(all[index]) && all.filter(isSelected).count == 1)
        }
        for attempt in 0..<5 {
            // After leaving a region, its row looks selected although Logic has nothing selected, so the
            // first look does not count.
            if attempt > 0, isPicked() { return }
            for other in rows() where isSelected(other) { AXHelpers.setAttribute(other, kAXSelectedAttribute, kCFBooleanFalse) }
            try? await Task.sleep(for: .milliseconds(200))
            let all = rows()
            if all.indices.contains(index), !isSelected(all[index]) { AXHelpers.setAttribute(all[index], kAXSelectedAttribute, kCFBooleanTrue) }
            if await FilePanel.wait(1, { isPicked() ? true : nil }) == true { return }
        }
        throw Failure(message: "Logic did not select the region (selected rows: \(rows().filter(isSelected).count) of \(rows().count))")
    }

    // MARK: - Filters

    /// Shows every kind of event. Returns the switches to press again to undo it.
    func showAll() -> [AXUIElement] {
        let kinds: Set = ["Notes", "Progr. Change", "Pitch Bend", "Controller", "Aftertouch", "Poly Aftertouch", "Syst. Exclusive"]
        let hidden = AXHelpers.getChildren(root).filter {
            AXHelpers.getRole($0) == kAXCheckBoxRole && kinds.contains(AXHelpers.getTitle($0) ?? "")
                && (AXHelpers.getValue($0) as? NSNumber)?.boolValue == false
        }
        hidden.forEach { AXHelpers.performAction($0, kAXPressAction) }
        return hidden
    }

    // MARK: - Changing

    /// The list's MIDI Out button. While it is on, Logic plays every event it selects or changes.
    private var midiOut: AXUIElement? { AXHelpers.findChild(of: root, role: kAXCheckBoxRole, description: "MIDI Out") }

    private static func isOn(_ button: AXUIElement) -> Bool? { (AXHelpers.getValue(button) as? NSNumber)?.boolValue }

    /// Turns MIDI Out on or off and returns how it was. Nil when Logic did not do it.
    func setMIDIOut(_ on: Bool) async -> Bool? {
        guard let button = midiOut, let was = Self.isOn(button) else { return nil }
        for _ in 0..<3 where Self.isOn(button) != on {
            AXHelpers.performAction(button, kAXPressAction)
            _ = await FilePanel.wait(1) { Self.isOn(button) == on ? true : nil }
        }
        return Self.isOn(button) == on ? was : nil
    }

    private func isSelected(_ row: AXUIElement) -> Bool { AXHelpers.getAttribute(row, kAXSelectedAttribute) == true }

    /// Selects one row and nothing else. Logic changes every selected event along with the one it is told to.
    func select(_ row: AXUIElement) async throws {
        for _ in 0..<3 {
            for other in rows() where !CFEqual(other, row) && isSelected(other) {
                AXHelpers.setAttribute(other, kAXSelectedAttribute, kCFBooleanFalse)
            }
            if !isSelected(row) { AXHelpers.setAttribute(row, kAXSelectedAttribute, kCFBooleanTrue) }
            if await FilePanel.wait(0.5, { rows().filter(isSelected).count == 1 && isSelected(row) ? true : nil }) == true { return }
        }
        throw Failure(message: "Logic did not select the event")
    }

    /// The selected row. A change in time moves an event to another row, and the selection goes along.
    private func selectedRow(_ last: AXUIElement?) -> AXUIElement? {
        if let last, isSelected(last) { return last }
        return rows().first(where: isSelected)
    }

    private static func sliders(_ row: AXUIElement, _ field: Field) -> [AXUIElement] {
        let cells = content(row)
        let index = switch field {
        case .position: 2
        case .status: 3
        case .channel: 4
        case .number: 5
        case .value: 6
        case .length: 7
        }
        guard cells.indices.contains(index), let cell = cells[index] else { return [] }
        return AXHelpers.getRole(cell) == kAXSliderRole ? [cell]
            : AXHelpers.getChildren(cell).filter { AXHelpers.getRole($0) == kAXSliderRole }
    }

    /// Steps one number of the selected event to `target`. `visit` sees every step and can stop there.
    @discardableResult
    func step(
        _ field: Field, _ segment: Int = 0, to target: Int, velocity: Bool = false,
        visit: ((AXUIElement) -> Bool)? = nil
    ) async throws -> Bool {
        var row: AXUIElement?, last: Int?, idle = 0
        while idle < 60 {
            if Task.isCancelled { throw Failure(message: "Cancelled while changing an event") }
            guard let current = selectedRow(row) else { throw Failure(message: "The event is no longer selected") }
            row = current
            await reveal(current)
            let sliders = Self.sliders(current, field)
            guard sliders.indices.contains(segment), let raw = Self.number(sliders[segment]) else {
                idle += 1
                try? await Task.sleep(for: .milliseconds(10))
                continue
            }
            let now = velocity ? Self.velocity(raw) : Int(raw)
            if now == last, now != target {
                idle += 1
                try? await Task.sleep(for: .milliseconds(5))
                // Logic can miss a step while it redraws.
                guard idle % 10 == 0 else { continue }
            } else {
                if visit?(current) == true { return true }
                idle = 0
            }
            if now == target { return true }
            last = now
            let wanted = velocity ? (Double(target) + 0.5) * 33_554_432 : Double(target)
            AXHelpers.setAttribute(sliders[segment], kAXValueAttribute, NSNumber(value: wanted))
        }
        return false
    }

    /// Sets a position or length. Raising comes first, so a length never passes through zero.
    func set(_ field: Field, to segments: [Int]) async throws {
        func shown() async -> [Int]? {
            await selectedEvent().flatMap { event in
                Self.segments((field == .position ? event.position : event.length) ?? "", fill: 0)
            }
        }
        guard let start = await shown(), start.count == segments.count else { throw Failure(message: "Cannot read the event's \(field)") }
        let order = segments.indices.sorted { a, _ in segments[a] > start[a] }
        // A step past the end of a bar or beat carries into the number before it, so go over them again.
        for _ in 0..<3 {
            if await shown() == segments { return }
            for index in order { try await step(field, index, to: segments[index]) }
        }
        let end = await shown()
        guard end == segments else {
            throw Failure(message: "The event's \(field) reads \(end.map { Self.dotted($0) } ?? "nothing"), not \(Self.dotted(segments))")
        }
    }

    func set(_ field: Field, to value: Int, velocity: Bool = false) async throws {
        guard try await step(field, to: value, velocity: velocity) else { throw Failure(message: "Logic did not set the event's \(field) to \(value)") }
    }

    func selectedEvent() async -> Event? {
        guard let row = selectedRow(nil) else { return nil }
        return await read(row)
    }

    /// Adds an event at the playhead and leaves it selected, copying the last one of its kind.
    func create(kind: String) async throws {
        guard let button = AXHelpers.findChild(of: root, role: kAXButtonRole, description: "Create new Event"),
              let popup = AXHelpers.getChildren(root).first(where: { AXHelpers.getRole($0) == kAXPopUpButtonRole }) else {
            throw Failure(message: "The Event List has no button to add events")
        }
        let previous = AXHelpers.getValue(popup) as? String
        if previous != kind { try await choose(kind, in: popup) }
        let before = rows().count
        AXHelpers.performAction(button, kAXPressAction)
        let added = await FilePanel.wait(5) { rows().count == before + 1 && selectedRow(nil) != nil ? true : nil }
        guard added == true, rows().filter(isSelected).count == 1 else { throw Failure(message: "Logic did not add an event") }
    }

    /// The kind of event the add button makes.
    var kindToCreate: String? {
        AXHelpers.getChildren(root).first { AXHelpers.getRole($0) == kAXPopUpButtonRole }.flatMap { AXHelpers.getValue($0) as? String }
    }

    func restoreKind(_ kind: String?) async {
        guard let kind, kindToCreate != kind,
              let popup = AXHelpers.getChildren(root).first(where: { AXHelpers.getRole($0) == kAXPopUpButtonRole }) else { return }
        try? await choose(kind, in: popup)
    }

    private func choose(_ title: String, in popup: AXUIElement) async throws {
        func menu() -> AXUIElement? { AXHelpers.findChild(of: popup, role: kAXMenuRole) }
        // A window that has just opened can ignore the first request.
        var opened: AXUIElement?
        for _ in 0..<4 where opened == nil {
            AXHelpers.performAction(popup, kAXPressAction)
            opened = await FilePanel.wait(1, menu)
        }
        guard let open = opened else { throw Failure(message: "The Event List's menu did not open.") }
        guard let item = AXHelpers.getChildren(open).first(where: { AXHelpers.getTitle($0) == title }) else {
            AXHelpers.performAction(open, kAXCancelAction)
            throw Failure(message: "The Event List cannot add \(title)")
        }
        AXHelpers.performAction(item, kAXPressAction)
        guard await FilePanel.wait(2, { (AXHelpers.getValue(popup) as? String) == title && menu() == nil ? true : nil }) == true else {
            throw Failure(message: "The Event List did not switch to \(title)")
        }
    }

    /// Takes back an event that could not be finished.
    func deleteSelected() async {
        let selected = rows().filter(isSelected)
        if selected.count == 1 { try? await delete(selected[0]) }
    }

    func delete(_ row: AXUIElement) async throws {
        var names: CFArray?
        AXUIElementCopyActionNames(row, &names)
        let before = rows().count
        // Logic names its own actions "Name:Delete\nTarget:0x0\nSelector:(null)".
        guard let action = (names as? [String] ?? []).first(where: { $0.hasPrefix("Name:Delete") }),
              AXHelpers.performAction(row, action),
              await FilePanel.wait(3, { rows().count == before - 1 ? true : nil }) == true else {
            throw Failure(message: "Logic did not delete the event")
        }
    }
}
