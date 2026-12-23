import Foundation

/// Controls Logic as a Mackie Control surface. Logic keeps listening to it in the background,
/// and it reaches the parameters of any plug-in, including Audio Units that hide them from
/// Accessibility.
actor MackieChannel: Channel {
    let id: ChannelID = .mackie
    private let surface = MackieControl()

    enum Button {
        static let track: UInt8 = 0x28, send: UInt8 = 0x29, pan: UInt8 = 0x2A, plugin: UInt8 = 0x2B, instrument: UInt8 = 0x2D
        static let bankLeft: UInt8 = 0x2E, bankRight: UInt8 = 0x2F, channelRight: UInt8 = 0x31
        static let flip: UInt8 = 0x32, nameValue: UInt8 = 0x34
        static let control: UInt8 = 0x48
        static let read: UInt8 = 0x4A, touch: UInt8 = 0x4D, latch: UInt8 = 0x4E
        static let stop: UInt8 = 0x5D, play: UInt8 = 0x5E, cycle: UInt8 = 0x56, click: UInt8 = 0x59
        static let up: UInt8 = 0x60, down: UInt8 = 0x61, left: UInt8 = 0x62, right: UInt8 = 0x63
        static let firstSelect: UInt8 = 0x18, firstKnob: UInt8 = 0x20, firstTouch: UInt8 = 0x68
    }

    private static let disabled = ProcessInfo.processInfo.environment["LOGIC_PRO_MCP_NO_SURFACE"] == "1"

    struct Failure: Error { let message: String }

    /// The ports open on first use, so a server nobody uses adds nothing to Logic.
    func start() async throws {}

    func stop() async { surface.close() }

    func healthCheck() async -> ChannelHealth {
        if Self.disabled { return .unavailable("Turned off by LOGIC_PRO_MCP_NO_SURFACE") }
        guard ProcessUtils.isLogicProRunning else { return .unavailable("Logic Pro is not running") }
        if !surface.isOpen { return .healthy(detail: "Opens on first use") }
        return surface.state.messages > 0
            ? .healthy(detail: "Logic is connected")
            : .healthy(detail: "Open, but Logic has not answered yet")
    }

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        do {
            try await connect()
            switch operation {
            case "surface.select":
                guard let index = params["index"].flatMap(Int.init) else { return .error("Missing index") }
                return try await select(index)
            case "surface.levels": return try await levels(params)
            case "surface.get_parameters": return try await getParameters(params)
            case "surface.set_parameter": return try await setParameter(params)
            case "surface.set_insert": return try await setInsert(params)
            case "surface.set_send": return try await setSend(params)
            case "surface.set_output": return try await setOutput(params)
            case "automation.write_points": return try await writeAutomation(params)
            case "automation.draw": return try await draw(params)
            case "automation.check": return try await check(params)
            case "automation.set_mode": return try await setAutomationMode(params["mode"] ?? "")
            case "transport.toggle_cycle": return try await toggle(Button.cycle, name: "Cycle")
            case "transport.toggle_metronome": return try await toggle(Button.click, name: "Metronome")
            case "transport.goto_position": return try await goToBar(params["position"] ?? "")
            default: return .error("Unsupported control surface operation: \(operation)")
            }
        } catch let failure as Failure {
            return .error(failure.message)
        } catch {
            return .error("The control surface failed: \(error)")
        }
    }

    // MARK: - Talking to Logic

    private func connect() async throws {
        guard !surface.isOpen || surface.state.messages == 0 else { return }
        // Logic misses ports that come back before it has let go of the old ones, as when one server
        // follows another at once. Then they have to go away for a while and come back.
        for attempt in 0..<2 {
            if attempt > 0 {
                surface.close()
                try? await Task.sleep(for: .seconds(2))
            }
            try await surface.open()
            // Logic finds the ports, asks what they are and then draws everything once.
            if await wait(6, { ($0.position != nil || $0.lights.count > 3) && !$0.line(0).isEmpty }) {
                await settle(200)
                return
            }
        }
        let dialog = FilePanel.dialogText().map { "Logic is showing a dialog: \"\($0)\". Close it" }
        throw Failure(message: "Logic did not connect to the control surface. "
            + (dialog ?? "Check Logic Pro > Control Surfaces > Setup for \"Mackie Control\"") + ", then try again.")
    }

    private func wait(_ seconds: Double, _ condition: (MackieState) -> Bool) async -> Bool {
        let end = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        while !condition(surface.state) {
            if ContinuousClock.now >= end { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    /// Waits until Logic has been quiet for a moment.
    private func settle(_ quiet: Int = 60) async {
        var seen = surface.state.messages, still = 0
        for _ in 0..<200 where still < quiet {
            try? await Task.sleep(for: .milliseconds(10))
            let now = surface.state.messages
            still = now == seen ? still + 10 : 0
            seen = now
        }
    }

    /// Presses a button and waits for Logic to start answering. False when it stays silent.
    @discardableResult
    private func press(_ note: UInt8, holding modifiers: [UInt8] = [], quiet: Int = 60) async -> Bool {
        let before = surface.state.messages
        await surface.press(note, holding: modifiers)
        let answered = await wait(0.7) { $0.messages != before }
        await settle(quiet)
        return answered
    }

    // MARK: - Parameters

    /// Shows the selected track's instrument, or the audio effect in `slot`, on the knobs.
    private func showPlugin(slot: Int?) async throws {
        let button = slot == nil ? Button.instrument : Button.plugin
        if !surface.state.lights.contains(button) { await press(button) }
        if !surface.state.showsOnePlugin {
            // One knob per track: press the selected track's. It may be in another bank of eight.
            var presses = 0
            while selectedCell == nil, presses < 32, await press(Button.bankLeft) { presses += 1 }
            presses = 0
            while selectedCell == nil, presses < 32, await press(Button.bankRight) { presses += 1 }
            guard let cell = selectedCell else { throw Failure(message: "The control surface does not show the selected track") }
            let name = surface.state.cells(1)[cell]
            guard slot != nil || !["", "--", "-"].contains(name) else {
                throw Failure(message: "The selected track has no instrument")
            }
            await press(Button.firstKnob + UInt8(cell))
            guard surface.state.showsOnePlugin else {
                throw Failure(message: slot == nil ? "Logic did not show the instrument's parameters"
                    : "There is no audio effect in slot 1. Slots count from the top; the first must be in use.")
            }
        }
        if let slot {
            for _ in 0..<20 {
                guard let shown = surface.state.slot, shown != slot else { break }
                await press(shown < slot ? Button.down : Button.up)
            }
            guard surface.state.slot == slot else { throw Failure(message: "Logic did not show slot \(slot)") }
        }
    }

    private var selectedCell: Int? {
        (0..<8).first { surface.state.lights.contains(Button.firstSelect + UInt8($0)) }
    }

    /// The eight parameters on the knobs. `start` counts the parameters before the first one.
    private struct View { var page: MackieState.Page, start: Int }

    /// Presses a page button. Control moves whole pages (Alt would move by one parameter) and
    /// makes Logic take its "Page 2/63" message off the names again at once.
    private func pressPage(_ button: UInt8) async -> MackieState.Page? {
        surface.forgetPage()
        await press(button, holding: [Button.control], quiet: 50)
        // The names under the message come back a moment after it.
        _ = await wait(2.2) { MackieState.page(in: $0.line(0)) == nil }
        await settle(20)
        return surface.state.page
    }

    /// Goes to the page with a parameter, counted from 1.
    private func turn(to parameter: Int) async throws -> View {
        // Going left also lines the page up again when it was moved by single parameters.
        var shown = await pressPage(Button.left)
        // The page message can be missed right after another one.
        for _ in 0..<2 where shown == nil && parameter > 8 {
            await settle(200)
            await clearMessage()
            shown = await pressPage(Button.left)
        }
        guard let first = shown else {
            guard parameter <= 8 else { throw Failure(message: "This plug-in has only one page of parameters") }
            return View(page: .init(number: 1, count: 1), start: 0)
        }
        let wanted = (parameter - 1) / 8 + 1
        guard wanted <= first.count else { throw Failure(message: "This plug-in has fewer than \(parameter) parameters") }
        var view = View(page: first, start: (first.number - 1) * 8)
        while view.page.number > wanted {
            guard let page = await pressPage(Button.left), page.number == view.page.number - 1 else {
                throw Failure(message: "Logic stopped at page \(view.page.number) of \(view.page.count)")
            }
            view = View(page: page, start: (page.number - 1) * 8)
        }
        // The last page can only be numbered by comparing it with the one before.
        if view.page.number == view.page.count, view.page.count > 1,
           let page = await pressPage(Button.left) {
            view = View(page: page, start: (page.number - 1) * 8)
        }
        while view.page.number < wanted { view = try await turnRight(from: view) }
        return view
    }

    private func turnRight(from view: View) async throws -> View {
        let before = surface.state
        guard let page = await pressPage(Button.right), page.number == view.page.number + 1 else {
            throw Failure(message: "Logic stopped at page \(view.page.number) of \(view.page.count)")
        }
        let moved = page.number == page.count
            ? Self.shift(from: before.cells(0) + before.cells(1), to: surface.state.cells(0) + surface.state.cells(1)) : 8
        return View(page: page, start: view.start + moved)
    }

    /// Logic keeps the last page full, so it repeats the end of the page before. Returns how many
    /// parameters it really moved. Both lists hold eight names, then eight values.
    static func shift(from old: [String], to new: [String]) -> Int {
        (1..<8).first { shift in
            (0..<(8 - shift)).allSatisfy { old[$0 + shift] == new[$0] && old[$0 + shift + 8] == new[$0 + 8] }
        } ?? 8
    }

    /// Takes a passing message, such as a parameter's full name, off the display. Logic does this
    /// when a modifier is pressed; otherwise the message stays for two seconds.
    private func clearMessage(to base: MackieState? = nil) async {
        guard let base else {
            await press(Button.control, quiet: 50)
            return
        }
        for _ in 0..<4 {
            // Letting go of a fader shows its message once more, so Logic must see that first.
            try? await Task.sleep(for: .milliseconds(45))
            await surface.press(Button.control)
            guard await wait(0.7, { $0.sameDisplay(as: base) }) else { continue }
            // Another message sent right now would bring the old one back for a moment.
            try? await Task.sleep(for: .milliseconds(50))
            if surface.state.sameDisplay(as: base) { return }
        }
    }

    /// Makes the lower line show values and says which track and plug-in the knobs belong to.
    private func readTitle(slot: Int?) async throws -> String {
        await clearMessage()
        for _ in 0..<3 {
            await press(Button.nameValue)
            let title = surface.state.line(0)
            guard title.contains(/Track \d+ "/) else { continue }
            await press(Button.nameValue)
            await clearMessage()
            if slot != nil, title.contains(/Ins\.\d+ "-+"/) {
                throw Failure(message: "There is no audio effect in slot \(slot ?? 0)")
            }
            return title.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        }
        throw Failure(message: "Logic did not say which plug-in is shown")
    }

    /// With the faders flipped onto the parameters, touching one shows its full name and value.
    private func withFlippedFaders<T>(_ body: () async throws -> T) async throws -> T {
        if !surface.state.lights.contains(Button.flip) { await press(Button.flip) }
        guard surface.state.lights.contains(Button.flip) else { throw Failure(message: "Logic did not flip the faders") }
        let result: Result<T, any Error>
        do { result = .success(try await body()) } catch { result = .failure(error) }
        await press(Button.flip)
        return try result.get()
    }

    /// `base` is the display without any message on it.
    private func touch(_ cell: Int, base: MackieState) async -> (name: String, value: String) {
        let before = surface.state
        surface.send([0x90, Button.firstTouch + UInt8(cell), 0x7F])
        if await wait(0.7, { !$0.sameDisplay(as: before) }) { await settle(20) }
        return MackieState.popup(before: base, after: surface.state, cell: cell)
    }

    private func release(_ cell: Int) {
        surface.send([0x90, Button.firstTouch + UInt8(cell), 0x00])
    }

    private func getParameters(_ params: [String: String]) async throws -> ChannelResult {
        let first = params["first"].flatMap(Int.init) ?? 1
        let count = params["count"].flatMap(Int.init) ?? 40
        let search = params["search"]?.lowercased()
        try await showPlugin(slot: params["slot"].flatMap(Int.init))
        let title = try await readTitle(slot: params["slot"].flatMap(Int.init))
        var view = try await turn(to: first)
        var total: Int?
        let found = try await withFlippedFaders { () -> [String] in
            var lines: [String] = [], next = first
            while true {
                await settle(90)
                let base = surface.state
                let names = surface.state.cells(0), values = surface.state.cells(1)
                if view.page.number == view.page.count {
                    total = view.start + ((0..<8).last { !Self.isEmpty(names[$0]) } ?? -1) + 1
                }
                for cell in 0..<8 {
                    let number = view.start + cell + 1
                    guard number >= next, number < first + count, !Self.isEmpty(names[cell]) else { continue }
                    let full = await touch(cell, base: base)
                    release(cell)
                    // The next name would mix with this one.
                    await clearMessage(to: base)
                    let name = full.name.isEmpty ? names[cell] : full.name
                    let value = full.value.isEmpty ? values[cell] : full.value
                    if let search, !name.lowercased().contains(search) { continue }
                    lines.append("\(number). \(name) = \(value) (position \(Self.position(surface.state.faders[cell])))")
                }
                next = view.start + 9
                guard view.page.number < view.page.count, next < first + count else { return lines }
                view = try await turnRight(from: view)
            }
        }
        let size = total.map { "\($0)" } ?? "about \(view.page.count * 8)"
        let last = min(first + count - 1, total ?? .max)
        return .success("\(title)\nParameters \(first)-\(last) of \(size)\(search.map { " containing \"\($0)\"" } ?? ""):\n"
            + (found.isEmpty ? "none" : found.joined(separator: "\n")))
    }

    /// Listens to the meters of eight tracks next to each other, without selecting any.
    private func levels(_ params: [String: String]) async throws -> ChannelResult {
        let first = params["first_track"].flatMap(Int.init) ?? 0
        let seconds = params["seconds"].flatMap(Double.init) ?? 2
        var presses = 0
        while presses < 64, await press(Button.bankLeft) { presses += 1 }
        for _ in 0..<first { await press(Button.channelRight, quiet: 20) }
        // A meter falls slowly, so what sounded before is still on it for a moment.
        try? await Task.sleep(for: .milliseconds(300))
        surface.forgetPeaks()
        try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
        return .success("[" + surface.state.peaks.map(String.init).joined(separator: ",") + "]")
    }

    private static func isEmpty(_ name: String) -> Bool { ["", "-", "--"].contains(name) }

    /// Selects a track by its place in the Mixer. The caller checks which track Logic then reports.
    private func select(_ index: Int) async throws -> ChannelResult {
        var presses = 0
        while presses < 64, await press(Button.bankLeft) { presses += 1 }
        for _ in 0..<max(0, index - 7) { await press(Button.channelRight, quiet: 20) }
        let light = Button.firstSelect + UInt8(min(index, 7))
        if !surface.state.lights.contains(light) { await press(light) }
        guard await wait(0.5, { $0.lights.contains(light) }) else {
            throw Failure(message: "Logic did not select track \(index)")
        }
        return .success("{\"selected\":\(index)}")
    }

    private func setParameter(_ params: [String: String]) async throws -> ChannelResult {
        guard let number = params["parameter"].flatMap(Int.init), let expected = params["name"] else {
            throw Failure(message: "set_parameter needs parameter and name, as get_parameters lists them")
        }
        try await showPlugin(slot: params["slot"].flatMap(Int.init))
        let title = try await readTitle(slot: params["slot"].flatMap(Int.init))
        let view = try await turn(to: number)
        let cell = number - 1 - view.start
        guard (0..<8).contains(cell) else { throw Failure(message: "This plug-in has fewer than \(number) parameters") }
        return try await withFlippedFaders {
            let base = surface.state
            let before = await touch(cell, base: base)
            defer { release(cell) }
            guard before.name.caseInsensitiveCompare(expected) == .orderedSame else {
                throw Failure(message: "Parameter \(number) is \"\(before.name)\", not \"\(expected)\", so nothing was changed. "
                    + "Its number can change with the preset; run get_parameters again.")
            }
            let start = surface.state.faders[cell]
            var after = before.value
            if let position = params["position"].flatMap(Double.init) {
                after = await move(cell, to: Int((position * 16383).rounded()), base: base)
            } else if let wanted = params["value"].flatMap(Double.init) {
                guard let result = await approach(wanted, cell: cell, start: start, shown: before.value, base: base) else {
                    _ = await move(cell, to: start, base: base)
                    throw Failure(message: "\(before.name) reads \"\(before.value)\", and \(wanted) was not reached, "
                        + "so it was put back. Set it by position (0-1) instead.")
                }
                after = result
            }
            // Automation in Read mode takes a parameter back at once.
            if let position = params["position"].flatMap(Double.init),
               after == before.value, abs(Double(start) / 16383 - position) > 0.02 {
                await settle(100)
                guard abs(Double(surface.state.faders[cell]) / 16383 - position) <= 0.05 else {
                    throw Failure(message: "\(before.name) stayed at \(before.value). If the track has automation for it, that decides; change or delete the automation instead.")
                }
            }
            return .success("\(title)\n\(before.name): \(before.value) -> \(after) "
                + "(position \(Self.position(start)) -> \(Self.position(surface.state.faders[cell])))")
        }
    }

    /// Moves a touched fader and returns the value Logic then shows for it.
    private func move(_ cell: Int, to raw: Int, base: MackieState, again: Bool = false) async -> String {
        let raw = min(max(raw, 0), 16383)
        func send(_ raw: Int) { surface.send([0xE0 | UInt8(cell), UInt8(raw & 0x7F), UInt8(raw >> 7)]) }
        let before = surface.state.messages
        if !again { send(raw) }
        // Logic stays silent when the position is the one it was sent last, even when the parameter
        // has moved since. Coming from a little further away it takes it.
        let answered = again ? false : await wait(0.5) { $0.messages != before }
        if !answered {
            send(raw >= 1600 ? raw - 800 : raw + 800)
            try? await Task.sleep(for: .milliseconds(60))
            send(raw)
            _ = await wait(0.5) { $0.messages != before }
        }
        await settle(20)
        return MackieState.popup(before: base, after: surface.state, cell: cell).value
    }

    /// Steps towards the number, doubling each step, then halves the gap. It never jumps far past
    /// the target, so a level does not blast on the way.
    private func approach(_ wanted: Double, cell: Int, start: Int, shown: String, base: MackieState) async -> String? {
        guard let first = Self.number(in: shown) else { return nil }
        if first == wanted { return shown }
        let direction = wanted > first ? 1 : -1
        var near = start, far = start, step = 64, text = shown
        while true {
            far = min(max(near + direction * step, 0), 16383)
            text = await move(cell, to: far, base: base)
            guard let now = Self.number(in: text) else { return nil }
            if now == wanted { return text }
            if (now > wanted) == (direction > 0) { break }
            if far == 0 || far == 16383 { return nil }
            near = far
            step *= 2
        }
        var best = (error: Double.infinity, raw: far, text: text)
        while abs(far - near) > 1 {
            let middle = (near + far) / 2
            text = await move(cell, to: middle, base: base)
            guard let now = Self.number(in: text) else { return nil }
            if abs(now - wanted) < best.error { best = (abs(now - wanted), middle, text) }
            if now == wanted { return text }
            if (now > wanted) == (direction > 0) { far = middle } else { near = middle }
        }
        return await move(cell, to: best.raw, base: base)
    }

    static func position(_ raw: Int) -> String { String(format: "%.3f", Double(raw) / 16383) }

    /// The number in a value Logic shows, with kHz as Hz: "+3.4dB" is 3.4, "1.2 kHz" is 1200.
    /// Logic writes some values with the Mac's decimal comma.
    static func number(in text: String) -> Double? {
        guard let match = text.firstMatch(of: /([+-]?\d+(?:[.,]\d+)?)\s*(k?)/),
              let value = Double(match.1.replacing(",", with: ".")) else { return nil }
        return match.2 == "k" ? value * 1000 : value
    }

    // MARK: - Inserts, sends and outputs

    /// Shows one setting of every track, one knob per track, by holding an assignment button and
    /// pressing the knob under that setting's name. Returns the selected track's knob.
    private func showSetting(_ assignment: UInt8, named name: String, slot: Int?) async throws -> Int {
        surface.send([0x90, assignment, 0x7F])
        let listed = await wait(1.5) { $0.cells(1).contains(name) }
        let choice = surface.state.cells(1).firstIndex(of: name)
        if listed, let choice { await press(Button.firstKnob + UInt8(choice), quiet: 80) }
        surface.send([0x90, assignment, 0x00])
        await settle(120)
        guard listed else { throw Failure(message: "Logic did not offer \(name) on the control surface") }
        if surface.state.showsOnePlugin { await press(assignment, quiet: 120) }
        try await showSlot(slot)
        return try await selectedKnob()
    }

    private func showSlot(_ slot: Int?) async throws {
        guard let slot else { return }
        // Logic updates the slot number a moment after the names, so give it time before judging.
        for _ in 0..<20 {
            guard await wait(1, { $0.slot != nil }), let shown = surface.state.slot, shown != slot else { break }
            await press(shown < slot ? Button.down : Button.up)
            _ = await wait(0.5) { $0.slot != shown }
        }
        guard await wait(1, { $0.slot == slot }) else { throw Failure(message: "Logic did not show slot \(slot)") }
    }

    private func selectedKnob() async throws -> Int {
        var presses = 0
        while selectedCell == nil, presses < 32, await press(Button.bankLeft) { presses += 1 }
        presses = 0
        while selectedCell == nil, presses < 32, await press(Button.bankRight) { presses += 1 }
        guard let cell = selectedCell else { throw Failure(message: "The control surface does not show the selected track") }
        return cell
    }

    /// The display once Logic's passing messages are off it.
    private func cleanDisplay() async -> MackieState {
        for _ in 0..<3 { await clearMessage() }
        await settle(100)
        return surface.state
    }

    /// Turns a knob through its list, from the first entry on, until it shows `wanted`, and presses
    /// it to take the entry. Nothing is taken when the list does not have it.
    private func choose(_ wanted: String, cell: Int) async throws -> String {
        let base = await cleanDisplay()
        func turn(_ clicks: Int) async -> String {
            let before = surface.state
            surface.turn(cell, by: clicks)
            if await wait(0.35, { !$0.sameDisplay(as: before) }) { await settle(20) }
            return MackieState.popup(before: base, after: surface.state, cell: cell).value
        }
        var shown = "", same = 0
        for _ in 0..<60 where same < 2 {
            let next = await turn(-63)
            same = next == shown ? same + 1 : 0
            shown = next
        }
        var seen = [shown]
        same = 0
        while Self.entry(shown).caseInsensitiveCompare(wanted) != .orderedSame {
            let next = await turn(1)
            same = next == shown ? same + 1 : 0
            shown = next
            if same == 0 { seen.append(shown) }
            guard same < 4, seen.count < 2000 else {
                let near = seen.map(Self.entry).filter { $0.localizedCaseInsensitiveContains(wanted) }
                throw Failure(message: "\"\(wanted)\" is not in Logic's list, so nothing was changed. "
                    + (near.isEmpty ? "The list has \(seen.count) entries." : "Similar: \(near.joined(separator: ", "))"))
            }
        }
        // The display can be a step behind the knob, so it must hold still on the entry before it is taken.
        var steady = 0
        for _ in 0..<12 where steady < 2 {
            await settle(150)
            let now = MackieState.popup(before: base, after: surface.state, cell: cell).value
            if Self.entry(now).caseInsensitiveCompare(wanted) == .orderedSame { steady += 1 } else {
                steady = 0
                shown = await turn(-1)
            }
        }
        guard steady == 2 else {
            await clearMessage()
            throw Failure(message: "Logic's list did not stay on \"\(wanted)\", so nothing was changed")
        }
        await press(Button.firstKnob + UInt8(cell), quiet: 150)
        return wanted
    }

    /// "Channel EQ (s/s)" without the channel format.
    static func entry(_ shown: String) -> String {
        shown.replacing(/\s*\([ms57\d.]+\/[ms57\d.]+\)$/, with: "").trimmingCharacters(in: .whitespaces)
    }

    private func setInsert(_ params: [String: String]) async throws -> ChannelResult {
        guard let slot = params["slot"].flatMap(Int.init), let name = params["plugin"] else {
            throw Failure(message: "set_insert needs slot and plugin")
        }
        if !surface.state.lights.contains(Button.plugin) { await press(Button.plugin, quiet: 100) }
        if surface.state.showsOnePlugin { await press(Button.plugin, quiet: 100) }
        try await showSlot(slot)
        let cell = try await selectedKnob()
        let wanted = name.lowercased() == "none" ? "--" : name
        _ = try await choose(wanted, cell: cell)
        // Loading a plug-in can take a while, and Logic is silent until it is done.
        let empty = wanted == "--"
        await press(Button.pan, quiet: 100)
        await press(Button.plugin, quiet: 100)
        if surface.state.showsOnePlugin { await press(Button.plugin, quiet: 100) }
        guard await wait(10, { ["--", ""].contains($0.cells(1)[cell]) == empty }) else {
            throw Failure(message: "Logic did not \(empty ? "empty" : "fill") slot \(slot)")
        }
        if empty { return .success("Slot \(slot) is empty") }
        await press(Button.firstKnob + UInt8(cell), quiet: 100)
        let title = try await readTitle(slot: slot)
        guard title.localizedCaseInsensitiveContains(wanted) else {
            throw Failure(message: "Logic shows \(title) instead of \(wanted)")
        }
        return .success(title)
    }

    /// Touching a flipped fader shows the setting in full without changing it.
    private func readSetting(_ cell: Int) async throws -> String {
        let base = await cleanDisplay()
        return try await withFlippedFaders {
            let shown = await touch(cell, base: base).value
            release(cell)
            return shown
        }
    }

    private func setOutput(_ params: [String: String]) async throws -> ChannelResult {
        guard let wanted = params["to"] else { throw Failure(message: "set_output needs to") }
        let cell = try await showSetting(Button.track, named: "Output", slot: nil)
        let taken = try await choose(wanted, cell: cell)
        let shown = try await readSetting(cell)
        guard Self.entry(shown).caseInsensitiveCompare(taken) == .orderedSame else {
            throw Failure(message: "The output reads \"\(shown)\", not \"\(wanted)\"")
        }
        return .success("Output is \(shown)")
    }

    private func setSend(_ params: [String: String]) async throws -> ChannelResult {
        guard let slot = params["slot"].flatMap(Int.init) else { throw Failure(message: "set_send needs slot") }
        var report: [String] = []
        if let to = params["to"] {
            let wanted = to.lowercased() == "none" ? "--" : to
            let cell = try await showSetting(Button.send, named: "Dest", slot: slot)
            let taken = try await choose(wanted, cell: cell)
            let shown = try await readSetting(cell)
            guard Self.entry(shown).caseInsensitiveCompare(taken) == .orderedSame else {
                throw Failure(message: "Send \(slot) reads \"\(shown)\", not \"\(to)\"")
            }
            report.append(wanted == "--" ? "Send \(slot) is empty" : "Send \(slot) goes to \(shown)")
        }
        if let level = params["db"].flatMap(Double.init) {
            let cell = try await showSetting(Button.send, named: "Level", slot: slot)
            let base = await cleanDisplay()
            let shown = try await withFlippedFaders { () -> String in
                let before = await touch(cell, base: base)
                defer { release(cell) }
                let start = surface.state.faders[cell]
                // An empty send reads "-inf", which has no number to step from.
                var from = start, text = before.value
                if Self.number(in: text) == nil {
                    from = 200
                    text = await move(cell, to: from, base: base)
                }
                guard let result = await approach(level, cell: cell, start: from, shown: text, base: base) else {
                    _ = await move(cell, to: start, base: base)
                    throw Failure(message: "Send \(slot) reads \"\(text)\", and \(level) dB was not reached, so its level was put back")
                }
                return result
            }
            report.append("its level is \(shown)")
        }
        return .success(report.joined(separator: ", "))
    }

    // MARK: - Automation and transport

    struct AutomationPoint: Codable, Equatable {
        /// "17.1.1.1", or "17" for the start of a bar.
        var position: String
        /// 0 to 1 over the parameter's range, as get_parameters gives it.
        var value: Double
    }

    /// Beats from the start of the project. A division is a quarter of a beat and has 240 ticks.
    static func beats(_ segments: [Int], beatsPerBar: Int) -> Double {
        Double((segments[0] - 1) * beatsPerBar + segments[1] - 1) + (Double(segments[2] - 1) + Double(segments[3] - 1) / 240) / 4
    }

    /// The value between two points; on a jump, the later point's.
    static func value(at beat: Double, of points: [(beat: Double, value: Double)]) -> Double {
        guard let next = points.firstIndex(where: { $0.beat > beat }) else { return points.last?.value ?? 0 }
        guard next > 0 else { return points[0].value }
        let a = points[next - 1], b = points[next]
        return a.value + (b.value - a.value) * (beat - a.beat) / (b.beat - a.beat)
    }

    private func automationCell(_ params: [String: String], name: String) async throws -> Int {
        guard let parameter = params["parameter"].flatMap(Int.init) else {
            return try await showSetting(Button.track, named: name, slot: nil)
        }
        let slot = params["slot"].flatMap(Int.init)
        try await showPlugin(slot: slot)
        _ = try await readTitle(slot: slot)
        let cell = parameter - 1 - (try await turn(to: parameter)).start
        guard (0..<8).contains(cell) else { throw Failure(message: "This plug-in has fewer than \(parameter) parameters") }
        return cell
    }

    private func checkName(_ name: String, at cell: Int, params: [String: String], base: MackieState) async throws {
        guard let parameter = params["parameter"] else { return }
        let shown = await touch(cell, base: base).name
        release(cell)
        await clearMessage(to: base)
        guard shown.caseInsensitiveCompare(name) == .orderedSame else {
            throw Failure(message: "Parameter \(parameter) is \"\(shown)\", not \"\(name)\", so nothing was changed")
        }
    }

    /// A place on the track and, unless the value there stays as it is, the new one.
    struct DrawnPoint: Codable, Equatable {
        var position: String
        var value: Double?
    }

    private func plan(_ params: [String: String]) throws -> (name: String, points: [DrawnPoint]) {
        guard let name = params["name"],
              let points = params["plan"].flatMap({ try? JSONDecoder().decode([DrawnPoint].self, from: Data($0.utf8)) }) else {
            throw Failure(message: "Missing name or plan")
        }
        guard !surface.state.lights.contains(Button.play) else { throw Failure(message: "Logic is playing. Stop it first.") }
        return (name, points)
    }

    /// Creates points while Logic is stopped. The values are set in Read mode: in Touch mode a fader
    /// moved while stopped changes the automation point before the playhead.
    private func draw(_ params: [String: String]) async throws -> ChannelResult {
        let (name, points) = try plan(params)
        let cell = try await automationCell(params, name: name)
        // Touching the parameter in Touch mode makes it the one the track's automation shows.
        _ = try await setAutomationMode("touch")
        let picked: Result<Void, any Error>
        do {
            try await withFlippedFaders {
                let base = await cleanDisplay()
                try await checkName(name, at: cell, params: params, base: base)
                _ = await touch(cell, base: base)
                release(cell)
                await clearMessage(to: base)
            }
            picked = .success(())
        } catch { picked = .failure(error) }
        _ = try await setAutomationMode("read")
        try picked.get()
        try await withFlippedFaders {
            for point in points {
                try Task.checkCancellation()
                _ = try await goToBar(EventList.dotted(EventList.segments(point.position, fill: 1) ?? []))
                if let value = point.value { try await hold(value, cell: cell, at: point.position) }
                let failure = await AutomationMenu.createPoint()
                if point.value != nil {
                    release(cell)
                    await clearMessage()
                }
                if let failure { throw Failure(message: failure) }
            }
        }
        return .success("Created \(points.count) points")
    }

    /// Sets a value and waits until it stays, leaving the fader touched: once let go, it can return to
    /// the old curve. After the playhead moves, Logic also follows that curve a moment late.
    private func hold(_ value: Double, cell: Int, at position: String) async throws {
        for attempt in 0..<5 {
            await settle(150)
            let base = await cleanDisplay()
            _ = await touch(cell, base: base)
            _ = await move(cell, to: Int((value * 16383).rounded()), base: base, again: attempt > 0)
            var steady = 0
            for _ in 0..<30 where steady < 6 {
                try? await Task.sleep(for: .milliseconds(50))
                steady = abs(Double(surface.state.faders[cell]) / 16383 - value) <= 0.02 ? steady + 1 : 0
            }
            if steady == 6 { return }
            release(cell)
            await clearMessage()
        }
        throw Failure(message: "The value \(value) at \(position) did not stay; Logic shows \(String(format: "%.3f", Double(surface.state.faders[cell]) / 16383))")
    }

    /// Goes to every point and compares the value Logic shows there with the one that was wanted.
    private func check(_ params: [String: String]) async throws -> ChannelResult {
        let (name, points) = try plan(params)
        let cell = try await automationCell(params, name: name)
        let wrong = try await withFlippedFaders { () -> [String] in
            var wrong: [String] = []
            for point in points {
                guard let value = point.value else { continue }
                _ = try await goToBar(EventList.dotted(EventList.segments(point.position, fill: 1) ?? []))
                if !(await wait(1, { abs(Double($0.faders[cell]) / 16383 - value) <= 0.02 })) {
                    wrong.append("\(point.position): \(String(format: "%.3f", Double(surface.state.faders[cell]) / 16383)) instead of \(value)")
                }
            }
            return wrong
        }
        guard wrong.isEmpty else { throw Failure(message: "The automation reads " + wrong.joined(separator: ", ")) }
        return .success("Checked")
    }

    /// The position `ticks` later, or earlier when negative.
    static func shift(_ segments: [Int], by ticks: Int, beatsPerBar: Int) -> [Int] {
        let total = max(0, (((segments[0] - 1) * beatsPerBar + segments[1] - 1) * 4 + segments[2] - 1) * 240 + segments[3] - 1 + ticks)
        let divisions = total / 240, beats = divisions / 4
        return [beats / beatsPerBar + 1, beats % beatsPerBar + 1, divisions % 4 + 1, total % 240 + 1]
    }

    /// Plays the passage in Touch mode and moves the parameter's fader along the curve, the way a
    /// person writes automation. Logic replaces what was there while the fader is touched.
    private func writeAutomation(_ params: [String: String]) async throws -> ChannelResult {
        guard let points = params["points"].flatMap({ try? JSONDecoder().decode([AutomationPoint].self, from: Data($0.utf8)) }),
              let name = params["name"], let tempo = params["tempo"].flatMap(Double.init), tempo > 0,
              let beatsPerBar = params["beats_per_bar"].flatMap(Int.init), beatsPerBar > 0 else {
            throw Failure(message: "write_automation needs points, name, tempo and beats_per_bar")
        }
        let curve = points.compactMap { point in
            EventList.segments(point.position, fill: 1).map { (beat: Self.beats($0, beatsPerBar: beatsPerBar), value: point.value) }
        }
        guard curve.count == points.count, let first = curve.first, let last = curve.last,
              zip(curve, curve.dropFirst()).allSatisfy({ $0.beat <= $1.beat }) else {
            throw Failure(message: "The points must be in order")
        }
        let seconds = (last.beat - first.beat) * 60 / tempo
        guard seconds <= 180 else { throw Failure(message: "The points span \(Int(seconds)) seconds. Write at most 180 at a time.") }
        guard !surface.state.lights.contains(Button.play) else {
            throw Failure(message: "Logic is playing. Stop it first; writing automation plays the passage itself. Nothing was changed.")
        }

        let cell = try await automationCell(params, name: name)
        let cycled = surface.state.lights.contains(Button.cycle)
        if cycled { await press(Button.cycle) }
        let result: Result<Void, any Error>
        do {
            guard !surface.state.lights.contains(Button.cycle) else { throw Failure(message: "Could not turn Cycle off") }
            try await withFlippedFaders {
                let base = await cleanDisplay()
                try await checkName(name, at: cell, params: params, base: base)
                // One bar to get going, except at the very start.
                let bar = Int(first.beat) / beatsPerBar + 1
                _ = try await goToBar("\(max(bar - 1, 1)).1.1.1")
                _ = try await setAutomationMode("touch")
                try await perform(curve, cell: cell, beatsPerBar: beatsPerBar, tempo: tempo)
            }
            result = .success(())
        } catch { result = .failure(error) }
        if surface.state.lights.contains(Button.play) { await surface.press(Button.stop) }
        _ = await wait(2) { !$0.lights.contains(Button.play) }
        _ = try? await setAutomationMode("read")
        if cycled, !surface.state.lights.contains(Button.cycle) { await press(Button.cycle) }
        await press(Button.pan)
        try result.get()
        return .success("Wrote \(name) in Touch mode; the track is in Read mode now")
    }

    private func perform(_ curve: [(beat: Double, value: Double)], cell: Int, beatsPerBar: Int, tempo: Double) async throws {
        func send(_ value: Double) {
            let raw = Int((min(max(value, 0), 1) * 16383).rounded())
            surface.send([0xE0 | UInt8(cell), UInt8(raw & 0x7F), UInt8(raw >> 7)])
        }
        let start = curve[0].beat, end = curve[curve.count - 1].beat
        let clock = ContinuousClock()
        var touched = false, sent = -1.0
        defer { if touched { release(cell) } }
        func grab() {
            surface.send([0x90, Button.firstTouch + UInt8(cell), 0x7F])
            touched = true
        }
        // At the very start there is no time to grab the fader once Logic plays.
        if start == 0 { grab(); send(curve[0].value); sent = curve[0].value }
        await surface.press(Button.play)
        guard await wait(3, { $0.lights.contains(Button.play) }) else { throw Failure(message: "Logic did not start playing") }

        // The time display arrives in steps; the clock fills in between them.
        var shown = surface.state.position ?? [1, 1, 1, 1], seen = clock.now
        let limit = clock.now + .seconds((end - start + Double(beatsPerBar) * 2) * 60 / tempo + 10)
        while true {
            try Task.checkCancellation()
            guard clock.now < limit, surface.state.lights.contains(Button.play) else {
                throw Failure(message: "Playback stopped before the last point, so only part of the automation was written")
            }
            if let now = surface.state.position, now != shown { shown = now; seen = clock.now }
            let elapsed = (clock.now - seen) / .milliseconds(1) / 1000
            let beat = Self.beats(shown, beatsPerBar: beatsPerBar) + min(elapsed, 0.25) * tempo / 60
            if beat >= start {
                if !touched { grab() }
                let value = Self.value(at: beat, of: curve)
                if abs(value - sent) > 0.0004 { send(value); sent = value }
                if beat >= end { break }
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        send(curve[curve.count - 1].value)
        try? await Task.sleep(for: .milliseconds(60))
    }

    private func setAutomationMode(_ mode: String) async throws -> ChannelResult {
        let buttons = ["read": Button.read, "touch": Button.touch, "latch": Button.latch]
        guard let button = buttons[mode] else { throw Failure(message: "mode must be read, touch or latch") }
        if !surface.state.lights.contains(button) { await press(button) }
        guard await wait(2, { $0.lights.contains(button) }) else {
            throw Failure(message: "Logic did not switch the track to \(mode)")
        }
        return .success("Automation mode of the selected track is \(mode)")
    }

    private func toggle(_ button: UInt8, name: String) async throws -> ChannelResult {
        let before = surface.state.lights.contains(button)
        await surface.press(button)
        guard await wait(0.6, { $0.lights.contains(button) != before }) else {
            throw Failure(message: "\(name) did not change")
        }
        return .success("\(name) is \(before ? "off" : "on")")
    }

    /// The jog wheel moves one bar per click and stops at the start of bars.
    private func goToBar(_ position: String) async throws -> ChannelResult {
        guard let bar = Self.wholeBar(position) else {
            guard let segments = EventList.segments(position, fill: 1), segments[0] <= 9999 else {
                throw Failure(message: "\(position) is not a position in bars")
            }
            // While the project plays, the position cannot be checked, so it is not set either.
            guard !surface.state.lights.contains(Button.play) else {
                throw Failure(message: "Logic is playing. Stop it to go to a place inside a bar, or give a whole bar.")
            }
            if let failure = await PositionDialog.go(to: segments) { throw Failure(message: failure) }
            guard await wait(1.5, { $0.position == segments }) else {
                let shown = surface.state.position.map(EventList.dotted) ?? "nowhere"
                throw Failure(message: "The playhead is at \(shown), not at \(EventList.dotted(segments))")
            }
            return .success("Playhead is at \(EventList.dotted(segments))")
        }
        for _ in 0..<8 {
            guard let now = surface.state.position else { throw Failure(message: "Logic's time display is not set to beats") }
            // While the project plays, the position moves on as soon as it gets there.
            if surface.state.lights.contains(Button.play), now[0] == bar { return .success("Playhead is at bar \(bar), playing on") }
            if now == [bar, 1, 1, 1] { return .success("Playhead is at bar \(bar)") }
            let clicks = bar == now[0] ? -1 : bar - now[0]
            for click in 0..<min(abs(clicks), 400) {
                surface.send([0xB0, 0x3C, clicks < 0 ? 0x41 : 0x01])
                if click % 8 == 7 { try? await Task.sleep(for: .milliseconds(10)) }
            }
            var last = now, still = 0
            for _ in 0..<100 where still < 10 {
                try? await Task.sleep(for: .milliseconds(10))
                let shown = surface.state.position ?? last
                still = shown == last ? still + 1 : 0
                last = shown
            }
        }
        throw Failure(message: "The playhead did not reach bar \(bar)")
    }

    static func wholeBar(_ position: String) -> Int? {
        let fields = position.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 4, fields.dropFirst().allSatisfy({ $0 == "1" }), let bar = Int(fields[0]),
              (1...999).contains(bar) else { return nil }
        return bar
    }
}
