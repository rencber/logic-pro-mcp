import ApplicationServices
import Foundation

/// Reads and sets the controls of one plug-in window through Accessibility.
///
/// Logic's own plug-ins expose every knob as an AXSlider whose AXDescription is the
/// parameter name ("Low Cut Frequency") and whose AXValueDescription is what Logic
/// shows ("110 Hz"). Switches are AXCheckBoxes. Plug-ins whose own drawing exposes
/// nothing are switched to Logic's Controls view, a table with one labelled row per parameter.
enum PluginWindow {
    struct Slot {
        let position: Int
        let name: String
        let element: AXUIElement
    }

    struct Parameter {
        enum Kind { case number, toggle, choice }
        let name: String
        let kind: Kind
        let find: () -> AXUIElement?
        /// A bare slider for the same value that takes a written position at once (Controls view).
        var bar: (() -> AXUIElement?)?
    }

    enum Setting: Equatable {
        case number(Double)
        case toggle(Bool)

        /// "on"/"off" and booleans are switches; everything else must be a number.
        static func parse(_ value: Any) -> Setting? {
            if let number = value as? NSNumber {
                if CFGetTypeID(number) == CFBooleanGetTypeID() { return .toggle(number.boolValue) }
                return number.doubleValue.isFinite ? .number(number.doubleValue) : nil
            }
            guard let text = (value as? String)?.trimmingCharacters(in: .whitespaces).lowercased() else { return nil }
            if ["on", "true"].contains(text) { return .toggle(true) }
            if ["off", "false"].contains(text) { return .toggle(false) }
            return PluginWindow.number(from: text).map(Setting.number)
        }
    }

    /// The number in a readout: "-1,5 dB" is -1.5, "3.9:1" is 3.9, "1.2 kHz" is 1200
    /// and "1.0 s" is 1000, so a time or frequency keeps rising when Logic changes unit.
    static func number(from readout: String?) -> Double? {
        guard let readout else { return nil }
        let text = readout.replacingOccurrences(of: "\u{2212}", with: "-")
            .replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("-\u{221E}") || text.lowercased().hasPrefix("-inf") { return -.infinity }
        guard let match = text.range(of: #"^[+-]?\d+(\.\d+)?"#, options: .regularExpression),
              let value = Double(text[match]) else { return nil }
        let unit = text[match.upperBound...].trimmingCharacters(in: .whitespaces).lowercased()
        return unit.hasPrefix("khz") || unit == "s" ? value * 1000 : value
    }

    /// Inserted plug-ins on a strip, top to bottom, numbered from 1 as Logic draws them.
    static func slots(on strip: AXUIElement) -> [Slot] {
        AXHelpers.getChildren(strip).reversed().compactMap { slot -> (String, AXUIElement)? in
            guard AXHelpers.getRole(slot) == kAXGroupRole,
                  AXHelpers.findChild(of: slot, role: kAXCheckBoxRole, description: "bypass") != nil,
                  AXHelpers.findChild(of: slot, role: kAXButtonRole, description: "open") != nil
            else { return nil }
            return (AXHelpers.getDescription(slot) ?? "", slot)
        }.enumerated().map { Slot(position: $0 + 1, name: $1.0, element: $1.1) }
    }

    /// Open plug-in windows of one track, or of every track.
    /// Nil when the slot has no power button to read. Logic's own button is called "bypass".
    static func isBypassed(_ slot: Slot) -> Bool? {
        AXHelpers.findChild(of: slot.element, role: kAXCheckBoxRole, description: "bypass")
            .flatMap { AXHelpers.getValue($0) as? NSNumber }?.boolValue
    }

    static func setBypassed(_ bypassed: Bool, _ slot: Slot) async -> Bool {
        guard isBypassed(slot) != bypassed else { return true }
        guard let button = AXHelpers.findChild(of: slot.element, role: kAXCheckBoxRole, description: "bypass"),
              AXHelpers.performAction(button, kAXPressAction) else { return false }
        return await FilePanel.wait(2) { isBypassed(slot) == bypassed ? true : nil } == true
    }

    static func windows(titled title: String?) -> [AXUIElement] {
        guard let app = AXLogicProElements.appRoot() else { return [] }
        let all: [AXUIElement] = AXHelpers.getAttribute(app, kAXWindowsAttribute) ?? []
        return all.filter {
            (title == nil || AXHelpers.getTitle($0) == title)
                && AXHelpers.findChild(of: $0, role: kAXCheckBoxRole, description: "compare") != nil
        }
    }

    /// The plug-in name at the foot of its window.
    static func shows(_ plugin: String, in window: AXUIElement) -> Bool {
        AXHelpers.getChildren(window).contains {
            AXHelpers.getRole($0) == kAXStaticTextRole && (AXHelpers.getValue($0) as? String) == plugin
        }
    }

    static func close(_ window: AXUIElement) {
        if let button = AXHelpers.findChild(of: window, role: kAXButtonRole, description: "close") {
            AXHelpers.performAction(button, kAXPressAction)
        }
    }

    enum View { case controls, editor }

    /// Switch the window to Logic's Controls view, or back to the plug-in's own drawing.
    static func show(_ view: View, in window: AXUIElement) -> Bool {
        guard let button = AXHelpers.findChild(of: window, role: kAXMenuButtonRole, description: "view") else { return false }
        func menu() -> AXUIElement? { AXHelpers.findChild(of: button, role: kAXMenuRole) }
        /// Logic opens and closes the menu a moment later, and a menu left open blocks every other one.
        func wait(_ seconds: Double, until done: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if done() { return true }
                Thread.sleep(forTimeInterval: 0.02)
            }
            return done()
        }
        // A window that has just opened can ignore the first request.
        for _ in 0..<3 where menu() == nil {
            AXHelpers.performAction(button, kAXShowMenuAction)
            _ = wait(1) { menu() != nil }
        }
        guard let open = menu() else { return false }
        // The other view is called "Editor", or by the plug-in's name ("Analog Lab V").
        let items = AXHelpers.getChildren(open).filter { !(AXHelpers.getTitle($0) ?? "").isEmpty }
        let controls = items.first { AXHelpers.getTitle($0) == "Controls" }
        let editor = controls == nil ? nil : items.first { AXHelpers.getTitle($0) != "Controls" }
        guard let item = view == .controls ? controls : editor else {
            // Logic ignores AXCancel here, and Escape would go to whichever app is in front.
            AXHelpers.performAction(open, kAXCancelAction)
            return false
        }
        let pressed = AXHelpers.performAction(item, kAXPressAction)
        _ = wait(1) { menu() == nil }
        return pressed
    }

    /// The Side Chain menu in the window's header, which only plug-ins with a side chain have.
    static func sideChainMenu(in window: AXUIElement) -> AXUIElement? {
        let children = AXHelpers.getChildren(window)
        guard let label = children.firstIndex(where: {
            AXHelpers.getRole($0) == kAXStaticTextRole && (AXHelpers.getValue($0) as? String) == "Side Chain:"
        }) else { return nil }
        return [label - 1, label + 1].filter(children.indices.contains).map { children[$0] }
            .first { AXHelpers.getRole($0) == kAXPopUpButtonRole }
    }

    /// Picks the side chain's source. `wanted` is an entry as Logic writes it, "Kick (Audio 1)", or
    /// either half of it. Returns nil once Logic shows it, otherwise what went wrong.
    static func setSideChain(_ wanted: String, in window: AXUIElement) -> String? {
        guard let button = sideChainMenu(in: window) else { return "This plug-in has no side chain. Nothing was changed." }
        func wait(_ seconds: Double, until done: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if done() { return true }
                Thread.sleep(forTimeInterval: 0.02)
            }
            return done()
        }
        func menu() -> AXUIElement? { AXHelpers.findChild(of: button, role: kAXMenuRole) }
        func openMenu() -> AXUIElement? {
            for _ in 0..<3 where menu() == nil {
                AXHelpers.performAction(button, kAXPressAction)
                _ = wait(1) { menu() != nil }
            }
            return menu()
        }
        func closeMenu(_ open: AXUIElement) {
            AXHelpers.performAction(open, kAXCancelAction)
            _ = wait(1) { menu() == nil }
        }
        guard let open = openMenu() else { return "The Side Chain menu did not open. Nothing was changed." }
        var items: [(title: String, element: AXUIElement)] = []
        func collect(_ menu: AXUIElement) {
            for item in AXHelpers.getChildren(menu) {
                if let submenu = AXHelpers.findChild(of: item, role: kAXMenuRole) {
                    collect(submenu)
                } else if let title = AXHelpers.getTitle(item), !title.isEmpty {
                    items.append((title, item))
                }
            }
        }
        collect(open)
        let matches = sideChainMatches(wanted, in: items.map(\.title))
        guard matches.count == 1 else {
            closeMenu(open)
            return (matches.isEmpty ? "There is no side chain source \"\(wanted)\"" : "\"\(wanted)\" fits more than one source")
                + ". Sources: \(items.map(\.title).joined(separator: ", ")). Nothing was changed."
        }
        AXHelpers.performAction(items[matches[0]].element, kAXPressAction)
        func shown() -> String { (AXHelpers.getValue(button) as? String) ?? "" }
        let title = items[matches[0]].title
        _ = wait(1) { menu() == nil }
        if wait(0.3, until: { shown() == title }) { return nil }
        // Logic can leave the old source on the button until the menu opens again, where the tick is right.
        guard let again = openMenu() else { return "The side chain could not be read back; Logic shows \"\(shown())\"" }
        items = []
        collect(again)
        let ticked = items.filter {
            let mark: String? = AXHelpers.getAttribute($0.element, kAXMenuItemMarkCharAttribute)
            return !(mark ?? "").isEmpty
        }.map(\.title)
        closeMenu(again)
        return ticked.contains(title) ? nil
            : "The side chain is \"\(ticked.first ?? shown())\", not \"\(title)\""
    }

    /// Whole entries win over halves, so "Bus 1" never also means "Bus 1 (Aux 1)".
    static func sideChainMatches(_ wanted: String, in titles: [String]) -> [Int] {
        func same(_ text: String) -> Bool { text.caseInsensitiveCompare(wanted) == .orderedSame }
        let whole = titles.indices.filter { same(titles[$0]) }
        if !whole.isEmpty { return whole }
        return titles.indices.filter { index in
            guard let match = titles[index].wholeMatch(of: /(.*) \((.*)\)/) else { return false }
            return same(String(match.1)) || same(String(match.2))
        }
    }

    static func controlsTable(in window: AXUIElement) -> AXUIElement? {
        AXHelpers.findDescendant(of: window, role: kAXTableRole, maxDepth: 3)
    }

    /// The Controls view: each row is a label ("Ratio:") followed by its control.
    private static func rowParameters(_ table: AXUIElement) -> [Parameter] {
        // One call for all rows: checking each one's role here made 500 parameters take 40 seconds.
        func rows() -> [AXUIElement] { AXHelpers.getChildren(table) }
        func label(_ cell: AXUIElement) -> String? {
            AXHelpers.findChild(of: cell, role: kAXStaticTextRole).flatMap { AXHelpers.getValue($0) as? String }
        }
        var used: [String: Int] = [:]
        return rows().enumerated().compactMap { index, row in
            guard AXHelpers.getRole(row) == kAXRowRole, let cell = AXHelpers.getChildren(row).first, let text = label(cell) else { return nil }
            let kind: Parameter.Kind
            let control: (AXUIElement) -> AXUIElement?
            if AXHelpers.findDescendant(of: cell, role: kAXSliderRole, maxDepth: 2) != nil {
                kind = .number
                // The slider inside the value box carries the readout; the bare one beside it does not.
                control = { cell in
                    AXHelpers.findChild(of: cell, role: kAXGroupRole)
                        .flatMap { AXHelpers.findChild(of: $0, role: kAXSliderRole) }
                        ?? AXHelpers.findChild(of: cell, role: kAXSliderRole)
                }
            } else if AXHelpers.findChild(of: cell, role: kAXCheckBoxRole) != nil {
                kind = .toggle
                control = { AXHelpers.findChild(of: $0, role: kAXCheckBoxRole) }
            } else if AXHelpers.findChild(of: cell, role: kAXPopUpButtonRole) != nil
                        || AXHelpers.findChild(of: cell, role: kAXRadioButtonRole) != nil {
                kind = .choice
                control = { cell in
                    AXHelpers.findChild(of: cell, role: kAXPopUpButtonRole)
                        ?? AXHelpers.getChildren(cell).first {
                            AXHelpers.getRole($0) == kAXRadioButtonRole
                                && AXValueExtractors.extractCheckboxState($0) == true
                        }
                }
            } else {
                return nil
            }
            let base = text.trimmingCharacters(in: CharacterSet(charactersIn: ": "))
            used[base, default: 0] += 1
            let name = used[base] == 1 ? base : "\(base) \(used[base]!)"
            let locate = { () -> AXUIElement? in
                let current = rows()
                guard current.indices.contains(index), let cell = AXHelpers.getChildren(current[index]).first,
                      label(cell) == text else { return nil }
                return cell
            }
            let bar = { () -> AXUIElement? in locate().flatMap { AXHelpers.findChild(of: $0, role: kAXSliderRole) } }
            return Parameter(
                name: name, kind: kind, find: { locate().flatMap(control) },
                bar: kind == .number && bar() != nil ? bar : nil
            )
        }
    }

    /// Every named slider and switch below the window's own header controls.
    static func parameters(in window: AXUIElement) -> [Parameter] {
        if let table = controlsTable(in: window) { return rowParameters(table) }
        var found: [Parameter] = []
        var names = Set<String>()
        func walk(_ parent: AXUIElement, depth: Int) {
            for (index, child) in AXHelpers.getChildren(parent).enumerated() {
                let role = AXHelpers.getRole(child)
                let kind: Parameter.Kind? = role == kAXSliderRole ? .number
                    : role == kAXCheckBoxRole && depth > 0 ? .toggle : nil
                if let kind, let role, let name = AXHelpers.getDescription(child), !name.isEmpty {
                    if names.insert(name).inserted {
                        found.append(Parameter(name: name, kind: kind) {
                            // Logic replaces the element after a change; its place in the parent stays.
                            let siblings = AXHelpers.getChildren(parent)
                            guard siblings.indices.contains(index) else { return nil }
                            let current = siblings[index]
                            return AXHelpers.getRole(current) == role && AXHelpers.getDescription(current) == name
                                ? current : nil
                        })
                    }
                } else if depth < 8 {
                    walk(child, depth: depth + 1)
                }
            }
        }
        walk(window, depth: 0)
        return found
    }

    static func readout(_ parameter: Parameter) -> String {
        guard let element = parameter.find() else { return "?" }
        switch parameter.kind {
        case .toggle:
            return AXValueExtractors.extractCheckboxState(element).map { $0 ? "on" : "off" } ?? "?"
        case .choice:
            return (AXHelpers.getValue(element) as? String) ?? AXHelpers.getTitle(element) ?? "?"
        case .number:
            let text = AXSteppedSlider.valueDescription(element)?.trimmingCharacters(in: .whitespaces) ?? ""
            return text.isEmpty ? AXSteppedSlider.rawValue(element).map { "\($0)" } ?? "?" : text
        }
    }

    /// Nil when Logic shows the setting afterwards, otherwise what went wrong.
    static func apply(_ setting: Setting, to parameter: Parameter) -> String? {
        switch (parameter.kind, setting) {
        case (.toggle, .toggle(let on)):
            guard let element = parameter.find(), let now = AXValueExtractors.extractCheckboxState(element) else {
                return "cannot read \(parameter.name)"
            }
            if now == on { return nil }
            AXHelpers.performAction(element, kAXPressAction)
            for _ in 0..<30 {
                if parameter.find().flatMap(AXValueExtractors.extractCheckboxState) == on { return nil }
                Thread.sleep(forTimeInterval: 0.02)
            }
            return "\(parameter.name) did not turn \(on ? "on" : "off")"
        case (.number, .number(let target)):
            if let slider = parameter.find(), AXHelpers.getAttribute(slider, kAXEnabledAttribute) == false {
                return "\(parameter.name) is switched off in the plug-in; turn its band or section on first"
            }
            let measure = { (slider: AXUIElement) -> Double? in
                let text = AXSteppedSlider.valueDescription(slider) ?? ""
                return text.trimmingCharacters(in: .whitespaces).isEmpty
                    ? AXSteppedSlider.rawValue(slider) : number(from: text)
            }
            if let bar = parameter.bar, let slider = bar(), let range = AXSteppedSlider.range(of: slider) {
                return approach(
                    target, name: parameter.name, range: range,
                    position: { bar().flatMap(AXSteppedSlider.rawValue) },
                    shown: { parameter.find().flatMap(measure) },
                    move: { position in
                        guard let slider = bar(),
                              AXHelpers.setAttribute(slider, kAXValueAttribute, NSNumber(value: position)) else { return false }
                        // The value box shows the new number a moment after the bar moves.
                        for _ in 0..<30 {
                            Thread.sleep(forTimeInterval: 0.02)
                            if parameter.find().flatMap(AXSteppedSlider.rawValue) == bar().flatMap(AXSteppedSlider.rawValue) { break }
                        }
                        Thread.sleep(forTimeInterval: 0.02)
                        return true
                    }
                )
            }
            let control = AXSteppedSlider.control(
                find: parameter.find, range: -Double.infinity...Double.infinity, measure: measure
            )
            // Threshold 0: ten at a time until a step stops helping, then one at a time.
            let outcome = SteppedControl.drive(
                to: target, control: control, policy: .init(coarseThreshold: 0, tolerance: 0.0005)
            )
            if case .failed(let failure) = outcome {
                return SteppedControl.message(for: failure, target: target, what: parameter.name) { "\($0)" }
            }
            return nil
        case (.choice, _): return "\(parameter.name) is a menu, which set_plugin cannot change"
        case (.toggle, .number): return "\(parameter.name) is a switch: use \"on\" or \"off\""
        case (.number, .toggle): return "\(parameter.name) needs a number"
        }
    }

    /// Walk a slider toward `target`, halving the stride each time it passes it, so a playing
    /// track never jumps to an extreme. Ends on the nearest position; puts the start back on failure.
    static func approach(
        _ target: Double, name: String, range: ClosedRange<Double>,
        position: () -> Double?, shown: () -> Double?, move: (Double) -> Bool
    ) -> String? {
        guard let start = position(), let first = shown() else { return "cannot read \(name)" }
        let span = range.upperBound - range.lowerBound
        let smallest = span > 2 ? 1 : span / 1000
        var stride = max(smallest, span > 2 ? (span / 16).rounded() : span / 16)
        var best = (position: start, distance: abs(target - first))
        var here = start, value = first
        for _ in 0..<80 {
            if abs(target - value) < 0.0005 { return nil }
            let next = min(range.upperBound, max(range.lowerBound, here + (target > value ? stride : -stride)))
            if next == here { break }
            guard move(next), let now = position(), let read = shown() else {
                _ = move(start)
                return "\(name) did not take a new value"
            }
            let passed = (target > value) != (target > read)
            if abs(target - read) < best.distance { best = (now, abs(target - read)) }
            here = now
            value = read
            if passed {
                if stride <= smallest { break }
                stride = max(smallest, span > 2 ? (stride / 2).rounded() : stride / 2)
            }
        }
        guard best.position != start || best.distance == abs(target - first) else { return "\(name) did not move" }
        return here == best.position || move(best.position) ? nil : "\(name) stopped at \(value)"
    }
}
