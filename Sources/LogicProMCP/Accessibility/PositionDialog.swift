import ApplicationServices
import Foundation

/// Navigate > Go To > Position…, for places inside a bar, which the control surface cannot reach.
enum PositionDialog {
    private static func window() -> AXUIElement? {
        let windows: [AXUIElement] = AXLogicProElements.appRoot().flatMap { AXHelpers.getAttribute($0, kAXWindowsAttribute) } ?? []
        return windows.first { AXHelpers.getTitle($0) == "Go To Position" }
    }

    /// Enters bar, beat, division and tick. Returns what went wrong, or nil. The caller checks where
    /// the playhead ended up.
    static func go(to segments: [Int]) async -> String? {
        guard await ProcessUtils.ensureLogicFrontmost() else { return "Could not bring Logic to the front" }
        guard let item = AXLogicProElements.menuItem(path: ["Navigate", "Go To", "Position…"]) else {
            return "Cannot find Navigate > Go To > Position"
        }
        AXHelpers.performAction(item, kAXPressAction)
        guard let dialog = await FilePanel.wait(3, window) else { return "Logic did not open Go To Position" }
        func close(_ button: String) async -> Bool {
            if let button = AXHelpers.findChild(of: dialog, role: kAXButtonRole, title: button) {
                AXHelpers.performAction(button, kAXPressAction)
            }
            return await FilePanel.wait(2) { window() == nil ? true : nil } == true
        }
        // The field for bars has the focus when the dialog opens.
        let field = await FilePanel.wait(1) {
            AXHelpers.getChildren(dialog).first {
                AXHelpers.getRole($0) == kAXGroupRole && AXHelpers.getAttribute($0, kAXFocusedAttribute) == true
            }
        }
        // Dots, not spaces: a space that misses the field would start playback.
        let text = segments.map(String.init).joined(separator: ".")
        guard let field, await FilePanel.typeText(text),
              await FilePanel.wait(1, {
                  (AXHelpers.getValue(field) as? String)?.trimmingCharacters(in: .whitespaces) == text ? true : nil
              }) == true else {
            _ = await close("Cancel")
            return "Could not type into Go To Position"
        }
        guard await FilePanel.type(FilePanel.returnKey) else {
            _ = await close("Cancel")
            return "Could not confirm Go To Position"
        }
        if await FilePanel.wait(0.6, { window() == nil ? true : nil }) == true { return nil }
        if await close("OK") { return nil }
        _ = await close("Cancel")
        return "Go To Position did not close"
    }
}
