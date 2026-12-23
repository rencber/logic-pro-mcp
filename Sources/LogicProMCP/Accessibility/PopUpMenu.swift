import ApplicationServices
import Foundation

/// Logic's own pop-up buttons open a menu that is not under the button in Accessibility. It is a
/// window of its own in the menu layer, so it is found by what is on screen there.
enum PopUpMenu {
    private static func open() -> AXUIElement? {
        guard let pid = ProcessUtils.logicProPID(),
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for window in windows where window[kCGWindowOwnerPID as String] as? Int32 == pid
            && window[kCGWindowLayer as String] as? Int == Int(CGWindowLevelForKey(.popUpMenuWindow)) {
            guard let bounds = window[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds) else { continue }
            var hit: AXUIElement?
            // Near the top edge there is always an entry.
            for y in stride(from: frame.minY + 12, to: frame.maxY, by: 12) {
                AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(frame.midX), Float(y), &hit)
                guard let found = hit else { continue }
                if AXHelpers.getRole(found) == kAXMenuRole { return found }
                if AXHelpers.getRole(found) == kAXMenuItemRole, let menu: AXUIElement = AXHelpers.getAttribute(found, kAXParentAttribute) { return menu }
            }
        }
        return nil
    }

    private static func titled(_ menu: AXUIElement) -> [AXUIElement] {
        AXHelpers.getChildren(menu).filter { !(AXHelpers.getTitle($0) ?? "").isEmpty }
    }

    /// Picks an entry by its path of titles, going into submenus.
    static func choose(from element: AXUIElement, opening action: String, path: [String]) async -> String? {
        if path.count == 1 { return await choose(from: element, opening: action, wanted: path[0]) { $0 == path[0] } }
        guard await ProcessUtils.ensureLogicFrontmost() else { return "Could not bring Logic to the front" }
        guard let menu = await shown(by: element, action) else { return "Logic's menu did not open" }
        var level = menu, item: AXUIElement?
        for title in path {
            item = await FilePanel.wait(1) { titled(level).first { AXHelpers.getTitle($0) == title } }
            guard let item else { break }
            if let below = AXHelpers.getChildren(item).first(where: { AXHelpers.getRole($0) == kAXMenuRole }) { level = below }
        }
        guard let item else {
            await close(menu)
            return "Logic's menu has no \(path.joined(separator: " > "))"
        }
        AXHelpers.performAction(item, kAXPressAction)
        guard await FilePanel.wait(2, { open() == nil ? true : nil }) == true else {
            await close(menu)
            return "Logic's menu stayed open"
        }
        return nil
    }

    private static func shown(by element: AXUIElement, _ action: String) async -> AXUIElement? {
        for _ in 0..<3 {
            AXHelpers.performAction(element, action)
            // The entries get their names a moment after the menu is there.
            if let menu = await FilePanel.wait(1.5, { open().flatMap { titled($0).isEmpty ? nil : $0 } }) { return menu }
        }
        if let left = open() { await close(left) }
        return nil
    }

    private static func close(_ menu: AXUIElement) async {
        AXHelpers.performAction(menu, kAXCancelAction)
        _ = await FilePanel.wait(1) { open() == nil ? true : nil }
    }

    /// Picks the only entry that `matches`. Returns what went wrong, or nil. A menu left open would
    /// block Logic, so it is closed in every case.
    static func choose(from button: AXUIElement, opening action: String = kAXPressAction, wanted: String, matches: (String) -> Bool) async -> String? {
        guard await ProcessUtils.ensureLogicFrontmost() else { return "Could not bring Logic to the front" }
        guard let menu = await shown(by: button, action) else { return "Logic's menu did not open" }
        // The names can also be gone for a moment.
        let fitting = await FilePanel.wait(1.5) { () -> [AXUIElement]? in
            let found = titled(menu).filter { matches(AXHelpers.getTitle($0) ?? "") }
            return found.isEmpty ? nil : found
        } ?? []
        guard fitting.count == 1 else {
            let names = titled(menu).compactMap(AXHelpers.getTitle).joined(separator: ", ")
            await close(menu)
            return "\"\(wanted)\" is not in Logic's menu: " + names
        }
        AXHelpers.performAction(fitting[0], kAXPressAction)
        guard await FilePanel.wait(2, { open() == nil ? true : nil }) == true else {
            await close(menu)
            return "Logic's menu stayed open"
        }
        return nil
    }
}
