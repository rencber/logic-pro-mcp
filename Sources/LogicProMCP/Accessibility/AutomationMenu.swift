import ApplicationServices
import Foundation

enum AutomationMenu {
    private static let path = ["Mix", "Create Track Automation", "Create 1 Automation Point for Visible Parameter"]

    /// Puts a point at the playhead on the selected track, for the parameter its automation shows,
    /// with the value it has now. Returns what went wrong, or nil.
    static func createPoint() async -> String? {
        guard let window = AXLogicProElements.mainWindow(), let tracks = AXLogicProElements.tracksPart(of: window),
              let area = AXHelpers.findDescendant(of: tracks, role: kAXGroupRole, description: "Tracks contents") else {
            return "Cannot find the Tracks area"
        }
        guard await ProcessUtils.ensureLogicFrontmost(), await AXLogicProElements.focusMainWindow() else {
            return "Could not bring Logic's main window to the front"
        }
        func ready() -> AXUIElement? {
            AXLogicProElements.menuItem(path: path).flatMap { AXHelpers.getAttribute($0, kAXEnabledAttribute) == true ? $0 : nil }
        }
        // Logic updates the menu a moment after the Tracks area gets the focus.
        for _ in 0..<4 {
            AXHelpers.setAttribute(area, kAXFocusedAttribute, kCFBooleanTrue)
            for _ in 0..<16 where ready() == nil { try? await Task.sleep(for: .milliseconds(50)) }
            if let item = ready() {
                guard AXHelpers.performAction(item, kAXPressAction) else { break }
                try? await Task.sleep(for: .milliseconds(150))
                return nil
            }
        }
        return "Logic does not offer \(path.joined(separator: " > ")) right now"
    }
}
