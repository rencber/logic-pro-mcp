import ApplicationServices
import Foundation

/// Moves the end of a region's loops through the "loop" handle Logic exposes on each region.
/// Needs no mouse or focus. The handle snaps, so every move is read back and corrected.
enum RegionLoop {
    struct Length: Equatable {
        var bars: Int
        var beats: Int
    }

    /// Exact length from "15 bars " or "14 bars 3 beats ". Nil if it is off the beat or unreadable.
    static func length(_ text: String) -> Length? {
        guard let match = text.wholeMatch(of: /\s*(?:(\d+)\s+bars?)?\s*(?:(\d+)\s+beats?)?\s*/),
              match.1 != nil || match.2 != nil else { return nil }
        return Length(bars: match.1.flatMap { Int($0) } ?? 0, beats: match.2.flatMap { Int($0) } ?? 0)
    }

    /// Approximate length in bars, counting beats, for converting points to bars.
    static func approximateBars(_ text: String, beatsPerBar: Double = 4) -> Double? {
        let bars = text.firstMatch(of: /(\d+)\s+bars?\b/).flatMap { Double($0.1) }
        let beats = text.firstMatch(of: /(\d+)\s+beats?\b/).flatMap { Double($0.1) }
        guard bars != nil || beats != nil else { return nil }
        return (bars ?? 0) + (beats ?? 0) / beatsPerBar
    }

    /// Start bar from "Region starts at 17 bars  and ends at 19 bars , ...". Nil if off the bar line.
    static func startBar(_ help: String) -> Int? {
        guard let match = help.firstMatch(of: /Region starts at\s+(\d+)\s+bars?\s+and ends/) else { return nil }
        return Int(match.1)
    }

    /// Regions in the Tracks area. Skips long lists such as the Browser, which are slow to walk.
    static func regions(in window: AXUIElement) -> [AXUIElement] {
        let containers: Set<String> = ["AXGroup", "AXSplitGroup", "AXScrollArea", "AXLayoutArea", "AXList"]
        var queue = [window]
        var next = 0
        var found: [AXUIElement] = []
        while next < queue.count, next < 2000 {
            let children = AXHelpers.getChildren(queue[next])
            next += 1
            if children.count > 500 { continue }
            for child in children {
                let role = AXHelpers.getRole(child) ?? ""
                if role == "AXLayoutItem", handle(of: child) != nil {
                    found.append(child)
                } else if containers.contains(role) {
                    queue.append(child)
                }
            }
        }
        return found
    }

    static func handle(of region: AXUIElement) -> AXUIElement? {
        let handles: [AXUIElement]? = AXHelpers.getAttribute(region, "AXHandles")
        return handles?.first { AXHelpers.getDescription($0) == "loop" }
    }

    /// Logic only lists the regions on screen, so the view moves along until the region is there.
    private static func scrollTo(_ name: String, startBar wanted: Int?, in window: AXUIElement) async -> [AXUIElement] {
        guard let tracks = AXLogicProElements.tracksPart(of: window),
              let contents = AXHelpers.findDescendant(of: tracks, role: kAXGroupRole, description: "Tracks contents"),
              let area: AXUIElement = AXHelpers.getAttribute(contents, kAXParentAttribute),
              let bar: AXUIElement = AXHelpers.getAttribute(area, kAXHorizontalScrollBarAttribute) else { return [] }
        let before: Double? = AXHelpers.getAttribute(bar, kAXValueAttribute)
        for step in 0...40 {
            AXHelpers.setAttribute(bar, kAXValueAttribute, NSNumber(value: Double(step) / 40))
            try? await Task.sleep(for: .milliseconds(150))
            let found = regions(in: window).filter {
                AXHelpers.getDescription($0) == name
                    && (wanted == nil || startBar(AXHelpers.getAttribute($0, kAXHelpAttribute) ?? "") == wanted)
            }
            if !found.isEmpty { return found }
        }
        if let before { AXHelpers.setAttribute(bar, kAXValueAttribute, NSNumber(value: before)) }
        return []
    }

    /// Selects one region and nothing else. Logic ignores AXSelected = false, but pressing a
    /// region clears the whole selection.
    private static func selectOnly(_ region: AXUIElement, in window: AXUIElement) async -> Bool {
        let wanted = key(region)
        for _ in 0..<3 {
            var selected = selectedKeys(in: window)
            if selected == [wanted] { return true }
            if !selected.isEmpty {
                AXHelpers.performAction(region, kAXPressAction)
                try? await Task.sleep(for: .milliseconds(400))
                selected = selectedKeys(in: window)
            }
            if selected.isEmpty {
                AXHelpers.setAttribute(region, kAXSelectedAttribute, kCFBooleanTrue)
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
        return selectedKeys(in: window) == [wanted]
    }

    private static func selectedKeys(in window: AXUIElement) -> Set<String> {
        Set(regions(in: window).filter { AXHelpers.getAttribute($0, kAXSelectedAttribute) == true }.map(key))
    }

    /// The editor below the Tracks area repeats the selected region with the same name and help.
    private static func key(_ region: AXUIElement) -> String {
        let help: String = AXHelpers.getAttribute(region, kAXHelpAttribute) ?? ""
        return (AXHelpers.getDescription(region) ?? "") + "|" + help
    }

    static func setEnd(name: String, endBar: Int, endBeat: Int = 1, startBar wanted: Int?) async -> ChannelResult {
        guard let window = AXLogicProElements.mainWindow() else {
            return .error("Cannot find the Logic Pro Tracks window")
        }
        var named = regions(in: window).filter { AXHelpers.getDescription($0) == name }
        if wanted == nil, let all = try? await EventEditor.starts(named: name), all.count > 1 {
            return .error("\(all.count) regions are named \"\(name)\", at \(all.joined(separator: ", ")). Pass start_bar to pick one")
        }
        if named.isEmpty { named = await scrollTo(name, startBar: wanted, in: window) }
        var seen: Set<String> = []
        let matches = named
            .sorted { (AXHelpers.frame($0)?.minY ?? 0) < (AXHelpers.frame($1)?.minY ?? 0) }
            .filter { region in
                (wanted == nil || startBar(AXHelpers.getAttribute(region, kAXHelpAttribute) ?? "") == wanted)
                    && seen.insert(key(region)).inserted
            }
        guard let region = matches.first else {
            return .error("No region on screen or reachable by scrolling is named \"\(name)\"\(wanted.map { " starts at bar \($0)" } ?? "")")
        }
        guard matches.count == 1 else {
            return .error("\(matches.count) regions are named \"\(name)\". Pass start_bar to pick one")
        }
        guard let start = startBar(AXHelpers.getAttribute(region, kAXHelpAttribute) ?? "") else {
            return .error("\"\(name)\" does not start on a bar line, or its start can't be read")
        }
        let target = Length(bars: endBar - start, beats: endBeat - 1)
        guard target.bars >= 0, target.beats >= 0, target != Length(bars: 0, beats: 0) else { return .error("The end must be after bar \(start), where the region starts") }

        // Logic ignores the handle unless the region is selected, and moves every selected region.
        let place = EventEditor.RegionTarget(name: name, track: nil, position: String(start))
        let wantedKey = key(region)
        for attempt in 0..<3 where selectedKeys(in: window) != [wantedKey] {
            if (try? await EventEditor.select(place)) == nil { _ = await selectOnly(region, in: window) }
            // Selecting can open the editor or move the view, which takes Logic a moment.
            for _ in 0..<15 where selectedKeys(in: window) != [wantedKey] { try? await Task.sleep(for: .milliseconds(100)) }
            if attempt < 2, selectedKeys(in: window).isEmpty { _ = await scrollTo(name, startBar: start, in: window) }
        }
        guard let region = regions(in: window).first(where: { key($0) == wantedKey }),
              selectedKeys(in: window) == [wantedKey] else {
            return .error("Can't select only \"\(name)\", so nothing was moved")
        }

        // The edge lands a fixed distance right of the position given to the handle.
        var offset = 27.0
        for _ in 0..<6 {
            guard let size: String = AXHelpers.getAttribute(region, "AXSizeDescription"),
                  let length = approximateBars(size), length > 0,
                  let frame = AXHelpers.frame(region) else {
                return .error("Can't read the length of \"\(name)\"")
            }
            if self.length(size) == target {
                return .success("\"\(name)\" now runs from bar \(start) to bar \(endBar) beat \(endBeat)")
            }
            guard let handle = handle(of: region), var point = AXHelpers.frame(handle)?.origin else {
                return .error("\"\(name)\" has no loop handle")
            }
            let wanted = frame.minX + (Double(target.bars) + Double(target.beats) / 4) * frame.width / length
            point.x = wanted - offset
            guard let value = AXValueCreate(.cgPoint, &point),
                  AXHelpers.setAttribute(handle, kAXPositionAttribute, value) else {
                return .error("Logic refused to move the loop end of \"\(name)\"")
            }
            try? await Task.sleep(for: .milliseconds(700))
            guard let moved = AXHelpers.frame(region) else { continue }
            offset += min(max((moved.maxX - wanted) / 2, -8), 8)
        }
        let size: String? = AXHelpers.getAttribute(region, "AXSizeDescription")
        return .error(
            "Could not land on bar \(endBar) beat \(endBeat). \"\(name)\" is now \(size ?? "an unknown length") long; use undo to go back"
        )
    }
}
