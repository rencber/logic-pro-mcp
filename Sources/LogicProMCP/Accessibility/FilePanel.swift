import ApplicationServices
import Foundation

/// Fills in the file panels Logic opens from its File menu. The panel only takes a path through
/// its "Go to the folder" field, which needs real keystrokes, so Logic must be in front.
enum FilePanel {
    private static let commandShiftG: (CGKeyCode, CGEventFlags) = (5, [.maskCommand, .maskShift])
    static let controlCommandE: (CGKeyCode, CGEventFlags) = (14, [.maskControl, .maskCommand])
    static let returnKey: (CGKeyCode, CGEventFlags) = (36, [])

    private static func windows() -> [AXUIElement] {
        AXLogicProElements.appRoot().flatMap { AXHelpers.getAttribute($0, kAXWindowsAttribute) } ?? []
    }

    private static func panel() -> AXUIElement? {
        windows().first { AXHelpers.getIdentifier($0) == "open-panel" }
    }

    private static func element(_ identifier: String, in root: AXUIElement, depth: Int = 4) -> AXUIElement? {
        for child in AXHelpers.getChildren(root) {
            if AXHelpers.getIdentifier(child) == identifier { return child }
            if depth > 0, let hit = element(identifier, in: child, depth: depth - 1) { return hit }
        }
        return nil
    }

    static func wait<T>(_ seconds: Double, _ find: () -> T?) async -> T? {
        for _ in 0..<max(1, Int(seconds * 20)) {
            if let found = find() { return found }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return nil }
        }
        return nil
    }

    /// Sends a key to whatever is in front, and only when that is Logic.
    static func type(_ key: (CGKeyCode, CGEventFlags)) async -> Bool {
        guard await ProcessUtils.ensureLogicFrontmost() else { return false }
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: key.0, keyDown: down) else {
                return false
            }
            event.flags = key.1
            event.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .milliseconds(30))
        }
        return true
    }

    /// Types characters into whatever has the focus, and only while Logic is in front.
    static func typeText(_ text: String) async -> Bool {
        guard await ProcessUtils.ensureLogicFrontmost() else { return false }
        for character in text.utf16 {
            for down in [true, false] {
                guard ProcessUtils.isLogicProFrontmost,
                      let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: 0, keyDown: down) else {
                    return false
                }
                event.flags = []
                event.keyboardSetUnicodeString(stringLength: 1, unicodeString: [character])
                event.post(tap: .cghidEventTap)
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        return true
    }

    /// Chooses `path` in the panel that is opening and confirms it. Returns nil on success,
    /// otherwise what went wrong, with the panel closed again.
    static func choose(_ path: String) async -> String? {
        guard let panel = await wait(5, panel) else { return "Logic did not open its file panel" }
        if let failure = await fill(panel, path) {
            if let sheet = element("GoToWindow", in: panel), let close = element("CloseButton", in: sheet) {
                AXHelpers.performAction(close, kAXPressAction)
                _ = await wait(1) { element("GoToWindow", in: panel) == nil ? true : nil }
            }
            if let cancel = element("CancelButton", in: panel) { AXHelpers.performAction(cancel, kAXPressAction) }
            return failure
        }
        return nil
    }

    private static func fill(_ panel: AXUIElement, _ path: String) async -> String? {
        var field: AXUIElement?
        for _ in 0..<3 where field == nil {
            guard await type(commandShiftG) else { return "Could not bring Logic to the front" }
            field = await wait(1.5) { element("PathTextField", in: panel) }
        }
        guard let field else { return "Logic's file panel did not open its path field" }
        AXHelpers.setAttribute(field, kAXValueAttribute, path as CFString)
        var closed = false
        for _ in 0..<4 where !closed {
            try? await Task.sleep(for: .milliseconds(400)) // The panel looks the path up first.
            AXHelpers.setAttribute(field, kAXFocusedAttribute, kCFBooleanTrue)
            guard await type(returnKey) else { return "Could not bring Logic to the front" }
            closed = await wait(1) { element("GoToWindow", in: panel) == nil ? true : nil } ?? false
        }
        guard closed else { return "Logic's file panel did not take the path \(path)" }
        let button = await wait(3) { () -> AXUIElement? in
            guard let ok = element("OKButton", in: panel) else { return nil }
            return AXHelpers.getAttribute(ok, kAXEnabledAttribute) == true ? ok : nil
        }
        guard let button, AXHelpers.performAction(button, kAXPressAction) else {
            return "Logic's file panel did not accept \(path)"
        }
        return nil
    }

    /// What a dialog Logic is showing says, or nil when there is none.
    static func dialogText() -> String? {
        for window in windows() where AXHelpers.getAttribute(window, kAXModalAttribute) == true {
            let texts = AXHelpers.getChildren(window).filter { AXHelpers.getRole($0) == kAXStaticTextRole }
                .compactMap { AXHelpers.getAttribute($0, kAXValueAttribute) as String? }.filter { !$0.isEmpty }
            return texts.isEmpty ? "a dialog without text" : texts.joined(separator: " ")
        }
        return nil
    }

    /// Presses a button in a dialog Logic is showing.
    static func pressInDialog(_ title: String) -> Bool {
        for window in windows() where AXHelpers.getAttribute(window, kAXModalAttribute) == true
            && AXHelpers.getIdentifier(window) != "open-panel" {
            if let button = AXHelpers.findDescendant(of: window, role: kAXButtonRole, title: title, maxDepth: 5) {
                return AXHelpers.performAction(button, kAXPressAction)
            }
        }
        return false
    }
}
