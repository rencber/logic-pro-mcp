import AVFoundation
import ApplicationServices
import CoreGraphics
import Foundation

/// Channel that reads and mutates Logic Pro state via the macOS Accessibility API.
/// Primary channel for state queries (transport, tracks, mixer) and UI mutations
/// (clicking mute/solo buttons, reading fader values, etc.)
actor AccessibilityChannel: Channel {
    let id: ChannelID = .accessibility

    /// Track types read from channel strips, by track name. Kept so types stay known
    /// after the Mixer closes; dropped when the project or Logic itself changes.
    private var knownTypes: [String: TrackType] = [:]
    private var knownTypesProject = ""

    func start() async throws {
        // Verify AX trust. If not trusted, the process needs to be added to
        // System Preferences > Privacy & Security > Accessibility.
        let trusted = PermissionChecker.checkAccessibility()
        guard trusted else {
            throw AccessibilityError.notTrusted
        }
        guard ProcessUtils.isLogicProRunning else {
            Log.warn("Logic Pro not running at AX channel start", subsystem: "ax")
            return
        }
        Log.info("Accessibility channel started", subsystem: "ax")
    }

    func stop() async {
        Log.info("Accessibility channel stopped", subsystem: "ax")
    }

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        guard ProcessUtils.isLogicProRunning else {
            return .error("Logic Pro is not running")
        }

        switch operation {
        // MARK: - Transport reads
        case "transport.get_state":
            return getTransportState()

        // MARK: - Transport mutations
        case "transport.toggle_cycle":
            return toggleTransportButton(named: "Cycle")
        case "transport.toggle_metronome":
            return toggleTransportButton(named: "Metronome")
        case "transport.set_tempo":
            return setTempo(params: params)
        case "transport.play":
            return setTransport(button: "Play", what: "Playback")
        case "transport.record":
            return setTransport(button: "Record", what: "Recording")
        case "transport.stop":
            return setTransport(button: "Stop", what: "Playback")

        // MARK: - Track reads
        case "track.get_tracks":
            return getTracks()
        case "automation.show": return await showAutomation(params["on"] != "false")
        case "track.delete":
            guard let index = params["index"].flatMap(Int.init) else { return .error("Missing 'index'") }
            return await deleteTrack(index, onlyIfEmpty: params["only_if_empty"] == "true", withRegions: params["with_regions"] == "true")
        case "track.get_selected":
            return getSelectedTrack()

        // MARK: - Track mutations
        case "track.select":
            return await selectTrack(params: params)
        case "track.set_mute":
            return await setTrackToggle(params: params, button: "Mute", stateKey: "muted")
        case "track.set_solo":
            return await setTrackToggle(params: params, button: "Solo", stateKey: "soloed")
        case "track.set_arm":
            return await setTrackToggle(params: params, button: "Record", stateKey: "armed")
        case "track.rename":
            return await renameTrack(params: params)
        case "track.set_color":
            return await setTrackColor(params: params)
        case "track.create_stack":
            return await createTrackStack(params: params)
        case "track.flatten_stack":
            return await flattenTrackStack(params: params)
        case "track.get_stack_kind":
            return await getStackKind(params: params)
        case "track.close_stacks":
            return await closeStacks()

        // MARK: - Mixer reads
        case "mixer.get_state":
            return getMixerState()
        case "mixer.get_channel_strip":
            return getChannelStrip(params: params)

        // MARK: - Mixer mutations
        case "mixer.set_volume":
            return await withMixer { setMixerValue(params: params, target: .volume) }
        case "mixer.set_pan":
            return await withMixer { setMixerValue(params: params, target: .pan) }
        case "mixer.set_master_volume":
            return await withMixer { setMasterVolume(params: params) }
        case "mixer.get_plugin", "mixer.set_plugin":
            return await usePlugin(params: params)
        case "mixer.set_send":
            return .error("Send adjustment not yet implemented via AX")
        case "mixer.set_input", "mixer.set_output":
            return .error("I/O routing not yet implemented via AX")
        case "mixer.toggle_eq":
            return .error("EQ toggle not yet implemented via AX")
        case "mixer.reset_strip":
            return .error("Strip reset not yet implemented via AX")

        // MARK: - Navigation
        case "nav.get_markers":
            return .error("Marker reading not yet implemented via AX")
        case "nav.rename_marker":
            return .error("Marker renaming not yet implemented via AX")

        // MARK: - Project
        case "project.get_info":
            return getProjectInfo()

        // MARK: - Regions
        case "region.get_regions":
            return .error("Region reading not yet implemented via AX")
        case "region.set_loop_end":
            guard let name = params["name"], let end = params["end_bar"].flatMap(Int.init) else {
                return .error("set_loop_end needs name and end_bar")
            }
            return await RegionLoop.setEnd(
                name: name, endBar: end, endBeat: params["end_beat"].flatMap(Int.init) ?? 1,
                startBar: params["start_bar"].flatMap(Int.init)
            )
        case "region.import_audio":
            return await importAudio(params)
        case "region.warp":
            guard let request = params["request"].flatMap({ try? JSONDecoder().decode(FlexTime.Request.self, from: Data($0.utf8)) }) else {
                return .error("Missing region")
            }
            do {
                return .success(try await FlexTime.warp(request) { path in await self.pressInTracksArea(path) })
            } catch { return .terminalError((error as? EventList.Failure)?.message ?? "\(error)") }
        case "cells.list", "cells.launch", "cells.stop", "cells.delete", "cells.add", "cells.place":
            do {
                let scene = params["scene"].flatMap(Int.init), track = params["track"].flatMap(Int.init)
                switch (operation, scene, track) {
                case ("cells.list", _, _):
                    try await LiveLoops.show()
                    return .success(LiveLoops.list())
                case ("cells.stop", _, _): return .success(try await LiveLoops.stop())
                case ("cells.launch", let scene?, let track?): return .success(try await LiveLoops.launch(scene: scene, track: track))
                case ("cells.launch", let scene?, nil): return .success(try await LiveLoops.launch(scene: scene))
                case ("cells.delete", let scene?, let track?): return .success(try await LiveLoops.delete(scene: scene, track: track))
                case ("cells.place", let scene?, _):
                    guard let bar = params["bar"].flatMap(Int.init) else { return .error("Missing bar") }
                    return .success(try await LiveLoops.place(scene: scene, bar: bar))
                default:
                    guard operation == "cells.add",
                          let target = params["request"].flatMap({ try? JSONDecoder().decode(EventEditor.RegionTarget.self, from: Data($0.utf8)) }) else {
                        return .error("Missing scene, track or region")
                    }
                    return .success(try await LiveLoops.add(target) { path in await self.pressInTracksArea(path) })
                }
            } catch { return .terminalError((error as? EventList.Failure)?.message ?? "\(error)") }
        case "region.export":
            guard let folder = params["folder"],
                  let target = params["request"].flatMap({ try? JSONDecoder().decode(EventEditor.RegionTarget.self, from: Data($0.utf8)) }) else {
                return .error("Missing region or folder")
            }
            return await exportAudio(folder: folder, region: target)
        case "region.delete_one":
            guard let target = params["request"].flatMap({ try? JSONDecoder().decode(EventEditor.RegionTarget.self, from: Data($0.utf8)) }) else {
                return .error("Missing region")
            }
            return await deleteRegion(target, withAutomation: params["with_automation"] == "true")
        case "region.select_one":
            guard let target = params["request"].flatMap({ try? JSONDecoder().decode(EventEditor.RegionTarget.self, from: Data($0.utf8)) }) else {
                return .error("Missing region")
            }
            do { return .success("Selected " + (try await EventEditor.selectOnly(target))) } catch {
                return .terminalError((error as? EventList.Failure)?.message ?? "\(error)")
            }
        case "region.select", "region.loop", "region.set_name", "region.move", "region.resize":
            return .error("Region operations not yet implemented via AX")

        case "region.list", "region.read_notes", "region.edit_notes", "automation.read_points", "automation.delete_points":
            return await editEvents(operation, request: Data((params["request"] ?? "{}").utf8))
        case "region.cut", "region.paste":
            guard let track = params["track"].flatMap(Int.init), let bar = params["bar"].flatMap(Int.init) else {
                return .error("Missing track or bar")
            }
            return await operation == "region.cut" ? cutRegion(track: track, bar: bar, target: params["target"].flatMap(Int.init) ?? track)
                : pasteRegion(track: track, bar: bar)
        case "region.write_notes":
            return await writeNotes(params)
        case "project.export_tracks":
            return await exportAudio(folder: params["folder"] ?? "")

        // MARK: - Plugins
        case "plugin.list", "plugin.insert", "plugin.bypass", "plugin.remove":
            return .error("Plugin operations not yet implemented via AX")

        // MARK: - Automation
        case "automation.get_mode":
            return .error("Automation mode reading not yet implemented via AX")
        case "automation.set_mode":
            return .error("Automation mode setting not yet implemented via AX")

        default:
            return .error("Unsupported AX operation: \(operation)")
        }
    }

    func healthCheck() async -> ChannelHealth {
        guard PermissionChecker.checkAccessibility() else {
            return .unavailable("Accessibility not trusted — add this process in System Preferences")
        }
        guard ProcessUtils.isLogicProRunning else {
            return .unavailable("Logic Pro is not running")
        }
        // Quick smoke test: can we reach the app root?
        guard AXLogicProElements.appRoot() != nil else {
            return .unavailable("Cannot access Logic Pro AX element")
        }
        return .healthy(detail: "AX connected to Logic Pro")
    }

    // MARK: - Transport

    private func getTransportState() -> ChannelResult {
        let containers = AXLogicProElements.transportContainers()
        guard !containers.isEmpty else {
            return .error("Cannot locate transport bar")
        }
        let state = AXValueExtractors.extractTransportState(from: containers)
        return encodeResult(state)
    }

    private func setTransport(button name: String, what: String) -> ChannelResult {
        guard let window = AXLogicProElements.mainWindow(),
              !AXLogicProElements.transportContainers(in: window).isEmpty else {
            return .error("Cannot locate Logic's transport bar")
        }
        let stopping = name == "Stop"
        let outcome = TransportSwitch.set(
            !stopping,
            read: {
                guard AXLogicProElements.isMainWindow(window) else { return nil }
                if !stopping { return AXLogicProElements.transportToggleIsOn(name, in: window) }
                return TransportSwitch.active(
                    play: AXLogicProElements.transportToggleIsOn("Play", in: window),
                    record: AXLogicProElements.transportToggleIsOn("Record", in: window)
                )
            },
            press: {
                let button = stopping
                    ? AXLogicProElements.findStopButton(in: window)
                    : AXLogicProElements.findTransportButton(named: name, window: window)
                guard let button, AXLogicProElements.isMainWindow(window) else { return false }
                return AXLogicProElements.pressTransportButton(button)
            }
        )
        guard AXLogicProElements.isMainWindow(window) else {
            return .terminalError("Logic's main window changed. Check the transport before retrying.")
        }
        return TransportSwitch.result(outcome, what: what, target: !stopping)
    }

    private func toggleTransportButton(named name: String) -> ChannelResult {
        guard let button = AXLogicProElements.findTransportButton(named: name) else {
            return .error("Cannot find transport button: \(name)")
        }
        guard AXHelpers.performAction(button, kAXPressAction) else {
            return .error("Failed to press transport button: \(name)")
        }
        return .success("{\"toggled\":\"\(name)\"}")
    }

    private func setTempo(params: [String: String]) -> ChannelResult {
        guard let target = TempoStepper.target(from: params) else {
            return .error("Missing or invalid 'bpm' parameter")
        }
        guard let window = AXLogicProElements.mainWindow() else {
            return .error("Cannot locate Logic's project window")
        }
        if let slider = AXLogicProElements.findTempoSlider(in: window) {
            let control = AXSteppedSlider.control(
                find: { AXLogicProElements.findTempoSlider(in: window) },
                range: AXSteppedSlider.range(of: slider) ?? 5...990
            )
            return TempoStepper.result(TempoStepper.drive(to: target, control: control), target: target)
        }
        // Older Logic: an editable tempo text field.
        guard AXLogicProElements.isMainWindow(window),
              let transport = AXLogicProElements.transportContainers(in: window).first else {
            return .error("Cannot locate Logic's transport bar")
        }
        let texts = AXHelpers.findAllDescendants(of: transport, role: kAXTextFieldRole, maxDepth: 4)
        for field in texts {
            let desc = AXHelpers.getDescription(field)?.lowercased() ?? ""
            guard desc.contains("tempo") || desc.contains("bpm") else { continue }
            let text = TempoStepper.format(target)
            AXHelpers.setAttribute(field, kAXValueAttribute, text as CFTypeRef)
            AXHelpers.performAction(field, kAXConfirmAction)
            Thread.sleep(forTimeInterval: ServerConfig.verifyAfterWriteDelay)
            let raw = AXHelpers.getValue(field)
            let shown = (raw as? NSNumber)?.doubleValue
                ?? (raw as? String).flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if let shown, abs(shown - target) <= TempoStepper.policy.tolerance {
                return .success("Tempo set to \(text) BPM (read back from Logic)")
            }
            let seen = shown.map { "\(TempoStepper.format($0)) BPM" } ?? "nothing readable"
            return .error("Wrote \(text) BPM to Logic's tempo field, but it shows \(seen)")
        }
        return .error("Cannot locate Logic's tempo control")
    }

    // MARK: - Tracks

    private func getTracks() -> ChannelResult {
        let headers = AXLogicProElements.allTrackHeaders()
        if headers.isEmpty {
            return .error("No track headers found — is a project open?")
        }
        return encodeResult(trackStates(headers))
    }

    /// Every track's state, with its type filled in from its channel strip.
    private func trackStates(_ headers: [AXUIElement]) -> [TrackState] {
        var tracks = headers.enumerated().map { index, header in
            AXValueExtractors.extractTrackState(from: header, index: index)
        }
        let title = AXLogicProElements.mainWindow().flatMap(AXHelpers.getTitle) ?? ""
        let project = "\(ProcessUtils.logicProPID() ?? 0) \(title)"
        if project != knownTypesProject {
            knownTypes = [:]
            knownTypesProject = project
        }
        let nameCounts = Dictionary(tracks.map { ($0.name, 1) }, uniquingKeysWith: +)
        knownTypes = knownTypes.filter { nameCounts[$0.key] == 1 }

        // The open Mixer shows every strip; the Inspector only the selected track's.
        var strips: [Int: AXUIElement] = [:]
        if let (_, mixerStrips) = Self.alignedMixerStrips(headers) {
            for row in headers.indices { strips[row] = mixerStrips[row] }
        } else if let (row, strip) = Self.inspectorStrip(for: tracks) {
            strips[row] = strip
        }
        for row in tracks.indices where tracks[row].type == .unknown {
            let name = tracks[row].name
            if let strip = strips[row], let type = AXValueExtractors.stripType(
                descriptions: Set(AXHelpers.getChildren(strip).compactMap(AXHelpers.getDescription)),
                headerIsRecordable: AXValueExtractors.isRecordable(headers[row])
            ) {
                tracks[row].type = type
                if nameCounts[name] == 1 { knownTypes[name] = type }
            } else if let type = knownTypes[name] {
                tracks[row].type = type
            }
        }
        return tracks
    }

    /// The selected track's Inspector strip, only when both carry the same name.
    private static func inspectorStrip(for tracks: [TrackState]) -> (Int, AXUIElement)? {
        let selected = tracks.indices.filter { tracks[$0].isSelected }
        guard selected.count == 1, let row = selected.first,
              let strip = AXLogicProElements.inspectorStrips().first,
              AXLogicProElements.stripName(strip) == tracks[row].name else { return nil }
        return (row, strip)
    }

    private func getSelectedTrack() -> ChannelResult {
        let headers = AXLogicProElements.allTrackHeaders()
        if let track = trackStates(headers).first(where: \.isSelected) {
            return encodeResult(track)
        }
        return .error("No track is currently selected")
    }

    private func selectTrack(params: [String: String]) async -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'index' parameter")
        }
        if let failure = await selectTracks([index]) {
            return .error(failure)
        }
        return .success("{\"selected\":\(index)}")
    }

    // MARK: - Selection, color, stacks

    /// Select exactly `indices` and read the selection back. Returns nil on
    /// success, otherwise why Logic did not take it. Color and stack commands
    /// act on the selection, so they must never run on an unconfirmed one.
    private func selectTracks(_ indices: [Int]) async -> String? {
        // Logic puts up a progress window for a moment while it connects; only one that stays is a question.
        for look in 0..<30 {
            guard let text = FilePanel.dialogText() else { break }
            guard look < 29 else { return "Logic is showing a dialog: \"\(text)\". Close it in Logic, then try again." }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let rail = AXLogicProElements.getTrackHeaders() else {
            return "Cannot locate the track list. Is a project open?"
        }
        let headers = AXLogicProElements.trackRows(of: rail)
        if let missing = indices.first(where: { !headers.indices.contains($0) }) {
            return "Track at index \(missing) not found (\(headers.count) tracks)"
        }
        let wanted = Set(indices)
        // Logic 13 ignores selection written to the track list but takes it from the Mixer,
        // so show the Mixer for as long as the selection takes when it is closed.
        let openedMixer = await openMixerIfClosed()
        defer { if openedMixer { Self.mixerSwitch().map { _ = AXHelpers.performAction($0, kAXPressAction) } } }
        if let (mixer, strips) = Self.alignedMixerStrips(headers) {
            AXHelpers.setAttribute(mixer, kAXSelectedChildrenAttribute, indices.map { strips[$0] } as CFArray)
            if await selectionSettles(headers, wanted) { return nil }
        }
        AXHelpers.setAttribute(rail, kAXSelectedChildrenAttribute, indices.map { headers[$0] } as CFArray)
        if await selectionSettles(headers, wanted) { return nil }
        for (row, header) in headers.enumerated() {
            AXHelpers.setAttribute(header, kAXSelectedAttribute, NSNumber(value: wanted.contains(row)))
        }
        if await selectionSettles(headers, wanted) { return nil }
        // Server 0.1.0 selected a track by pressing its header, which some older Logic versions accept.
        if indices.count == 1 {
            AXHelpers.performAction(headers[indices[0]], kAXPressAction)
            if await selectionSettles(headers, wanted) { return nil }
        }
        return "Logic did not accept the track selection \(indices), so nothing was changed. "
            + "Show the Mixer in the main window (press X in Logic) and try again, or select the "
            + "tracks in Logic yourself and repeat the call with use_selection: true."
    }

    /// The control bar's Mixer button, which is on while the Mixer is shown.
    private static func mixerSwitch() -> AXUIElement? {
        AXLogicProElements.mainWindow().flatMap {
            AXHelpers.findDescendant(of: $0, role: kAXCheckBoxRole, description: "Mixer", maxDepth: 3)
        }
    }

    /// True when this opened the Mixer, so the caller can close it again.
    private func openMixerIfClosed() async -> Bool {
        guard AXLogicProElements.getMixerArea() == nil, let button = Self.mixerSwitch(),
              AXValueExtractors.extractCheckboxState(button) == false,
              AXHelpers.performAction(button, kAXPressAction) else { return false }
        for _ in 0..<40 {
            if let mixer = AXLogicProElements.getMixerArea(), !AXHelpers.getChildren(mixer).isEmpty { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return true
    }

    /// Run `body` with the Mixer shown, and close it again if it was closed.
    private func withMixer(_ body: () -> ChannelResult) async -> ChannelResult {
        let opened = await openMixerIfClosed()
        defer { if opened { Self.mixerSwitch().map { _ = AXHelpers.performAction($0, kAXPressAction) } } }
        return body()
    }

    /// The Mixer and its strips, only when the strips line up with the tracks
    /// row for row, so a strip index always names the same track.
    private static func alignedMixerStrips(_ headers: [AXUIElement]) -> (AXUIElement, [AXUIElement])? {
        guard let mixer = AXLogicProElements.getMixerArea() else { return nil }
        let strips = AXHelpers.getChildren(mixer)
        let headerNames = headers.map(AXValueExtractors.extractTrackName)
        // A strip's AXDescription sometimes shows other text (measured: "140 1 4"),
        // but its name field's value is always the track name.
        let stripNames = strips.prefix(headers.count).map { AXLogicProElements.stripName($0) ?? "" }
        let stackRows = Set(headers.indices.filter { AXValueExtractors.isStackHeader(headers[$0]) })
        guard SessionOrganizer.mixerMatchesTracks(stripNames: Array(stripNames), trackNames: headerNames, stackRows: stackRows) else {
            return nil
        }
        return (mixer, strips)
    }

    private func selectionSettles(_ headers: [AXUIElement], _ wanted: Set<Int>) async -> Bool {
        for _ in 0..<8 {
            let matches = headers.indices.allSatisfy {
                AXValueExtractors.isRowSelected(headers[$0]) == wanted.contains($0)
            }
            if matches { return true }
            do { try await Task.sleep(for: .milliseconds(40)) } catch { return false }
        }
        return false
    }

    private static func selectedRows() -> [Int] {
        let headers = AXLogicProElements.allTrackHeaders()
        return headers.indices.filter { AXValueExtractors.isRowSelected(headers[$0]) }
    }

    private static func indexList(_ raw: String?) -> [Int]? {
        let parsed = raw?.split(separator: ",").compactMap { Int($0) } ?? []
        return parsed.isEmpty ? nil : parsed
    }

    /// Select the tracks named by `indices`, or confirm the user's own
    /// selection when `use_selection` is set. Returns the rows acted on.
    private func resolveTargets(_ params: [String: String]) async -> Result<[Int], AXFailure> {
        if let indices = Self.indexList(params["indices"]) {
            if let failure = await selectTracks(indices) { return .failure(AXFailure(failure)) }
            return .success(indices)
        }
        guard params["use_selection"] == "true" else {
            return .failure(AXFailure("Missing 'indices' (or use_selection: true)"))
        }
        let rows = Self.selectedRows()
        return rows.isEmpty ? .failure(AXFailure("No tracks are selected in Logic")) : .success(rows)
    }

    /// Logic greys out Track menu commands while it is in the background.
    private func pressMenu(_ path: [String]) async -> String? {
        let label = path.joined(separator: " > ")
        guard await ProcessUtils.ensureLogicFrontmost() else {
            return "Could not bring Logic Pro to the front; it disables \(label) in the background"
        }
        guard await AXLogicProElements.focusMainWindow() else { return "Could not bring Logic's main window to the front" }
        guard let item = AXLogicProElements.menuItem(path: path) else {
            return "Cannot find the menu item \(label)"
        }
        // A menu follows a new selection or focus a moment later.
        guard await FilePanel.wait(2, { AXHelpers.getAttribute(item, kAXEnabledAttribute) == false ? nil : true }) == true else {
            return "\(label) is disabled in Logic right now"
        }
        guard AXHelpers.performAction(item, kAXPressAction) else {
            return "Failed to press \(label)"
        }
        return nil
    }

    private static func trackNames() -> [String] {
        AXLogicProElements.allTrackHeaders().enumerated().map { AXValueExtractors.extractTrackState(from: $1, index: $0).name }
    }

    /// Deletes exactly this track and checks that it, and nothing else, is gone.
    private func deleteTrack(_ index: Int, onlyIfEmpty: Bool, withRegions: Bool) async -> ChannelResult {
        if let failure = await selectTracks([index]) { return .terminalError(failure) }
        if onlyIfEmpty {
            do {
                if try await EventEditor.hasRegion(on: index) { return .terminalError("Track \(index) is not empty, so it was not deleted") }
            } catch { return .terminalError((error as? EventList.Failure)?.message ?? "\(error)") }
            // Reading the regions must not have changed what is selected.
            if let failure = await selectTracks([index]) { return .terminalError(failure) }
        }
        let before = Self.trackNames()
        guard before.indices.contains(index) else { return .terminalError("Track \(index) not found") }
        let expected = Array(before[..<index] + before[(index + 1)...])
        if let failure = await pressMenu(["Track", "Delete Track"]) { return .terminalError(failure) }
        func outcome() async -> Bool? {
            await FilePanel.wait(4) { () -> Bool? in
                if Self.trackNames() == expected { return true }
                return FilePanel.dialogText() == nil ? nil : false
            }
        }
        var done = await outcome()
        // Logic can ask twice: about the regions, then about the automation.
        for _ in 0..<2 {
            guard done == false, let question = FilePanel.dialogText() else { break }
            let answer: String
            if question.contains("also deletes the regions") { answer = withRegions ? "Delete" : "Cancel" }
            else if question.contains("erase the automation data") { answer = withRegions ? "Erase" : "Don’t Erase" }
            else { break }
            guard FilePanel.pressInDialog(answer),
                  await FilePanel.wait(3, { FilePanel.dialogText() != question ? true : nil }) == true else { break }
            if answer == "Cancel" {
                return .terminalError("Track \(index), \"\(before[index])\", has regions on it, so it was not deleted. Pass with_regions: true to delete them as well")
            }
            done = await outcome()
        }
        if done == true { return .success("Deleted track \(index), \"\(before[index])\"") }
        if let question = FilePanel.dialogText() {
            return .terminalError("Logic is asking: \"\(question)\". Answer it in Logic; track \(index) is not deleted yet.")
        }
        return .terminalError("Logic did not delete track \(index) as expected. Its tracks are now: \(Self.trackNames().joined(separator: ", "))")
    }

    /// Edit menu commands act on the part of the window that has the focus.
    private func pressInTracksArea(_ path: [String]) async -> String? {
        guard let window = AXLogicProElements.mainWindow(),
              let tracks = AXLogicProElements.tracksPart(of: window),
              let area = AXHelpers.findDescendant(of: tracks, role: kAXGroupRole, description: "Tracks contents") else {
            return "Cannot find the Tracks area"
        }
        guard await ProcessUtils.ensureLogicFrontmost(), await AXLogicProElements.focusMainWindow() else {
            return "Could not bring Logic's main window to the front"
        }
        AXHelpers.setAttribute(area, kAXFocusedAttribute, kCFBooleanTrue)
        try? await Task.sleep(for: .milliseconds(300))
        return await pressMenu(path)
    }

    /// Deletes exactly one region and checks that every other one is still there.
    private func deleteRegion(_ target: EventEditor.RegionTarget, withAutomation: Bool) async -> ChannelResult {
        do {
            let before = try await EventEditor.listRegions().split(separator: "\n").map(String.init)
            let chosen = EventEditor.describe(try await EventEditor.pick(target).region)
            guard let index = before.firstIndex(of: chosen) else { return .terminalError("Cannot find \(chosen) in the project") }
            var expected = before
            expected.remove(at: index)
            if let failure = await pressInTracksArea(["Edit", "Delete"]) { return .terminalError(failure) }
            var now = before
            for _ in 0..<6 where now == before {
                try await Task.sleep(for: .milliseconds(300))
                if FilePanel.dialogText()?.contains("erase the automation data") == true {
                    _ = FilePanel.pressInDialog(withAutomation ? "Erase" : "Don’t Erase")
                    _ = await FilePanel.wait(3) { FilePanel.dialogText() == nil ? true : nil }
                }
                if let text = FilePanel.dialogText() { return .terminalError("Logic is asking: \"\(text)\". Answer it in Logic") }
                now = try await EventEditor.listRegions().split(separator: "\n").map(String.init)
            }
            guard now == expected || (expected.isEmpty && now.count == 1) else {
                return .terminalError(now == before ? "Logic did not delete \(chosen)" : "More than \(chosen) changed; use undo. The project has now:\n" + now.joined(separator: "\n"))
            }
            return .success("Deleted \(chosen)")
        } catch { return .terminalError((error as? EventList.Failure)?.message ?? "\(error)") }
    }

    /// Shows or hides the automation in the Tracks area and says how it was before.
    private func showAutomation(_ on: Bool) async -> ChannelResult {
        guard let tracks = AXLogicProElements.mainWindow().flatMap(AXLogicProElements.tracksPart),
              let button = AXHelpers.findAllDescendants(of: tracks, role: kAXCheckBoxRole, maxDepth: 6).first(where: {
                  (AXHelpers.getAttribute($0, kAXHelpAttribute) ?? "").contains("Show/Hide Automation")
              }) else { return .terminalError("Cannot find the button that shows automation") }
        func isOn() -> Bool { AXHelpers.getAttribute(button, kAXValueAttribute) == 1 }
        let before = isOn()
        if before != on {
            AXHelpers.performAction(button, kAXPressAction)
            for _ in 0..<40 where isOn() != on { try? await Task.sleep(for: .milliseconds(50)) }
            guard isOn() == on else {
                return .terminalError("Logic did not \(on ? "show" : "hide") automation")
            }
        }
        return .success(before ? "true" : "false")
    }

    private func cutRegion(track: Int, bar: Int, target: Int) async -> ChannelResult {
        do {
            try await EventEditor.prepareMove(from: track, bar: bar, to: target)
            if let failure = await pressInTracksArea(["Edit", "Cut"]) { return .terminalError(failure) }
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(200))
                if try await !EventEditor.hasRegion(on: track, bar: bar) { return .success("Cut") }
            }
            return .terminalError("Logic did not cut the region")
        } catch { return .terminalError((error as? EventList.Failure)?.message ?? "\(error)") }
    }

    private func pasteRegion(track: Int, bar: Int) async -> ChannelResult {
        if let failure = await pressInTracksArea(["Edit", "Paste"]) { return .terminalError(failure) }
        do {
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(200))
                if try await EventEditor.hasRegion(on: track, bar: bar) { return .success("Pasted") }
            }
            return .terminalError("Logic did not paste the region")
        } catch { return .terminalError((error as? EventList.Failure)?.message ?? "\(error)") }
    }

    private func editEvents(_ operation: String, request: Data) async -> ChannelResult {
        func decoded<T: Decodable>(_ type: T.Type) throws -> T {
            do { return try JSONDecoder().decode(type, from: request) } catch { throw EventList.Failure(message: "Invalid request") }
        }
        do {
            let report: String = switch operation {
            case "region.list": try await EventEditor.listRegions()
            case "region.read_notes": try await EventEditor.readNotes(decoded(EventEditor.RegionTarget.self))
            case "region.edit_notes": try await EventEditor.editNotes(decoded(EventEditor.NoteRequest.self))
            case "automation.read_points": try await EventEditor.readAutomation()
            default: try await EventEditor.deleteAutomation(decoded(EventEditor.AutomationRequest.self))
            }
            return .success(report)
        } catch let failure as EventList.Failure {
            return .terminalError(failure.message)
        } catch {
            return .terminalError("\(error)")
        }
    }

    /// Writes notes into a new region on a new track, by importing a MIDI file at the playhead.
    private func writeNotes(_ params: [String: String]) async -> ChannelResult {
        guard let json = params["sequence"],
              let sequence = try? JSONDecoder().decode(NoteSequence.self, from: Data(json.utf8)) else {
            return .error("Missing or invalid 'sequence'")
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("logic-pro-mcp-\(UUID().uuidString).mid")
        do { try sequence.midiFile().write(to: file) } catch { return .error("Could not write a MIDI file: \(error)") }
        defer { try? FileManager.default.removeItem(at: file) }
        let before = AXLogicProElements.allTrackHeaders().count
        guard before > 0 else { return .error("Cannot see the project's tracks. Is a project open?") }
        if let failure = await pressMenu(["File", "Import", "MIDI File…"]) { return .error(failure) }
        if let failure = await FilePanel.choose(file.path) { return .error(failure) }
        // Logic may offer to take the file's tempo. The project keeps its own.
        let added = await FilePanel.wait(10) { () -> Int? in
            _ = FilePanel.pressInDialog("No")
            let now = AXLogicProElements.allTrackHeaders().count
            return now > before ? now : nil
        }
        guard let added else {
            return .terminalError("Logic took the notes but no new track appeared, so check the project before trying again")
        }
        return .success("{\"track\":\(added - 1),\"notes\":\(sequence.notes.count),\"controls\":\(sequence.controls.count)}")
    }

    /// Puts an audio file on the selected track at the playhead and says which region that made.
    private func importAudio(_ params: [String: String]) async -> ChannelResult {
        guard let path = params["path"], let track = params["track"].flatMap(Int.init), let bar = params["bar"].flatMap(Int.init) else {
            return .error("Missing path, track or bar")
        }
        do {
            guard try await !EventEditor.hasRegion(on: track, bar: bar) else { return .error("Track \(track) already has a region at bar \(bar)") }
            let tracks = AXLogicProElements.allTrackHeaders().count
            if let failure = await pressMenu(["File", "Import", "Audio File…"]) { return .error(failure) }
            if let failure = await FilePanel.choose(path) { return .error(failure) }
            for _ in 0..<20 {
                try await Task.sleep(for: .milliseconds(500))
                if let text = FilePanel.dialogText() { return .terminalError("Logic asks something about the file: \(text)") }
                if try await EventEditor.hasRegion(on: track, bar: bar) {
                    let now = AXLogicProElements.allTrackHeaders().count
                    guard let region = try await EventEditor.find(on: track, at: "\(bar)") else { continue }
                    // Depending on the project's settings, Logic plays a file with another sample rate too fast or too slow.
                    if let tempo = params["tempo"].flatMap(Double.init), let perBar = params["beats_per_bar"].flatMap(Int.init),
                       let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
                       let parts = EventList.segments(region.length, fill: 0) {
                        let shown = (Double(parts[0] * perBar + parts[1]) + (Double(parts[2]) + Double(parts[3]) / 240) / 4) * 60 / tempo
                        let real = Double(file.length) / file.fileFormat.sampleRate
                        let rate = file.fileFormat.sampleRate
                        // Any other difference is Logic fitting a loop to the project's tempo.
                        if shown > 0, let project = [44100, 48000, 88200, 96000, 176400, 192000].first(where: {
                            $0 != rate && abs(rate * real / shown / $0 - 1) < 0.01
                        }) {
                            return .terminalError("Imported as \"\(region.name)\", but it plays at the wrong speed: the file has \(Int(rate)) Hz and the "
                                + "project \(Int(project)) Hz. Delete the region, convert the file (afconvert -f WAVE -d LEI24@\(Int(project)) in.wav out.wav) and import that")
                        }
                    }
                    return .success("Imported as \"\(region.name)\" to track \(track) at bar \(bar)" + (now == tracks ? "" : "; Logic also added \(now - tracks) tracks"))
                }
            }
            return .terminalError("Logic took the file, but no region appeared on track \(track) at bar \(bar)")
        } catch { return .terminalError((error as? EventList.Failure)?.message ?? "\(error)") }
    }

    /// Exports every track as an audio file with the settings last used in Logic's export panel.
    private func exportAudio(folder: String, region: EventEditor.RegionTarget? = nil) async -> ChannelResult {
        func files() -> [String: Int] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            return Dictionary(uniqueKeysWithValues: names.filter { !$0.hasPrefix(".") }.map { name in
                let attributes = try? FileManager.default.attributesOfItem(atPath: folder + "/" + name)
                return (name, (attributes?[.size] as? Int) ?? 0)
            })
        }
        guard files().isEmpty else { return .error("The folder is not empty, so nothing was exported: \(folder)") }
        let tracks = AXLogicProElements.allTrackHeaders().count
        if let region {
            do { _ = try await EventEditor.pick(region) } catch { return .terminalError((error as? EventList.Failure)?.message ?? "\(error)") }
            if let failure = await pressInTracksArea(["File", "Export", "Regions as Audio Files…"]) { return .error(failure) }
        } else if let failure = await pressMenu(["File", "Export", "All Tracks as Audio Files…"]) { return .error(failure) }
        if let failure = await FilePanel.choose(folder) { return .error(failure) }
        // Logic shows no end; the export is over when the files stop growing.
        var last: [String: Int] = [:], still = 0
        for _ in 0..<600 where still < 6 {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return .terminalError("Cancelled while Logic was exporting") }
            let now = files()
            still = !now.isEmpty && now == last && now.values.allSatisfy { $0 > 0 } ? still + 1 : 0
            last = now
        }
        guard !last.isEmpty else { return .terminalError("Logic wrote no files into \(folder)") }
        let state = still < 6 ? "Still being written after 5 minutes" : "Exported"
        return .success("\(state): \(last.count) files from \(region == nil ? "\(tracks) tracks" : "one region") in \(folder)\n" + last.keys.sorted().joined(separator: "\n"))
    }

    /// Wait for a control in a dialog, sheet or palette Logic just opened.
    /// Searches sheets on the main window and every other window, never the
    /// main window's whole tree, which is large and holds unrelated matches.
    private func waitForDialogControl(role: String?, label: String) async -> AXUIElement? {
        for _ in 0..<20 {
            guard let app = AXLogicProElements.appRoot() else { return nil }
            let windows: [AXUIElement] = AXHelpers.getAttribute(app, kAXWindowsAttribute) ?? []
            let main = AXLogicProElements.mainWindow()
            let roots = windows.flatMap { window -> [AXUIElement] in
                guard let main, CFEqual(window, main) else { return [window] }
                return AXHelpers.getChildren(window).filter { AXHelpers.getRole($0) == kAXSheetRole }
            }
            for root in roots {
                if let hit = AXHelpers.findDescendant(of: root, role: role, title: label, maxDepth: 8)
                    ?? AXHelpers.findDescendant(of: root, role: role, description: label, maxDepth: 8) {
                    return hit
                }
            }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return nil }
        }
        return nil
    }

    /// Close a dialog this channel opened so it does not block Logic.
    private func cancelDialog() async {
        if let cancel = await waitForDialogControl(role: kAXButtonRole, label: "Cancel") {
            AXHelpers.performAction(cancel, kAXPressAction)
        }
    }

    private static func stackRows() -> [SessionOrganizer.StackRow] {
        AXLogicProElements.allTrackHeaders().enumerated().compactMap { row, header in
            guard AXValueExtractors.isStackHeader(header) else { return nil }
            return SessionOrganizer.StackRow(index: row, name: AXValueExtractors.extractTrackState(from: header, index: row).name)
        }
    }

    private static func stackCount() -> Int { stackRows().count }

    private func waitForStackCount(_ isDone: (Int) -> Bool) async -> Bool {
        for _ in 0..<60 {
            if isDone(Self.stackCount()) { return true }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return false
    }

    private func setTrackColor(params: [String: String]) async -> ChannelResult {
        guard let colorStr = params["color"], let color = Int(colorStr), color >= 1 else {
            return .error("Missing or invalid 'color' parameter")
        }
        let rows: [Int]
        switch await resolveTargets(params) {
        case .success(let resolved): rows = resolved
        case .failure(let failure): return .error(failure.message)
        }
        let wasOpen = Self.colorPalette() != nil
        if !wasOpen, let failure = await pressMenu(["Track", "Assign Track Color…"]) {
            // Older Logic versions open the same palette from View > Show Colors.
            guard await pressMenu(["View", "Show Colors"]) == nil else { return .error(failure) }
        }
        var palette: AXUIElement?
        for _ in 0..<20 where palette == nil {
            palette = Self.colorPalette()
            if palette == nil {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return .error("Cancelled") }
            }
        }
        guard let palette else {
            return .error("Logic's color palette did not open")
        }
        if !wasOpen {
            // A newly opened palette is still moving into place.
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return .error("Cancelled") }
        }
        let cells = AXHelpers.findAllDescendants(of: palette, maxDepth: 4)
            .filter { AXHelpers.getChildren($0).isEmpty && Self.actions($0).contains(kAXPressAction) }
        let swatches = SessionOrganizer.paletteSwatches(cells.compactMap { cell -> (AXUIElement, CGPoint)? in
            guard let value: AXValue = AXHelpers.getAttribute(cell, kAXPositionAttribute) else { return nil }
            var origin = CGPoint.zero
            return AXValueGetValue(value, .cgPoint, &origin) ? (cell, origin) : nil
        })
        guard swatches.indices.contains(color - 1) else {
            return .error("Logic's palette has \(swatches.count) colors; choose 1-\(swatches.count)")
        }
        let (swatch, center) = swatches[color - 1]
        guard await ProcessUtils.ensureLogicFrontmost() else {
            return .error("Could not bring Logic Pro to the front to use the color palette")
        }
        // Logic 13's swatches report success to AXPress and do nothing, so a real click follows.
        AXHelpers.performAction(swatch, kAXPressAction)
        if await Self.undoBecomes("Undo Change Track Color", tries: 6) {
            return .unverified("{\"tracks\":\(rows),\"color\":\(color)}")
        }
        guard Self.click(at: center) else {
            return .error("Could not post a mouse click")
        }
        if await Self.undoBecomes("Undo Change Track Color", tries: 40) {
            // Logic does not expose track color to Accessibility; the undo entry is the readback.
            return .unverified("{\"tracks\":\(rows),\"color\":\(color)}")
        }
        return .error("Clicked Color \(color) but Logic recorded no change. If the tracks already have that color, nothing needed to change.")
    }

    private static func actions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        AXUIElementCopyActionNames(element, &names)
        return (names as? [String]) ?? []
    }

    private static func undoBecomes(_ title: String, tries: Int) async -> Bool {
        for _ in 0..<tries {
            if undoTitle() == title { return true }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return false
    }

    private static func colorPalette() -> AXUIElement? {
        guard let app = AXLogicProElements.appRoot() else { return nil }
        let windows: [AXUIElement] = AXHelpers.getAttribute(app, kAXWindowsAttribute) ?? []
        return windows.first {
            AXHelpers.getTitle($0) == "Color" && AXHelpers.getAttribute($0, kAXSubroleAttribute) == kAXFloatingWindowSubrole
        }
    }

    private static func undoTitle() -> String? {
        guard let bar = AXLogicProElements.getMenuBar(),
              let edit = AXHelpers.getChildren(bar).first(where: { AXHelpers.getTitle($0) == "Edit" }),
              let menu = AXHelpers.getChildren(edit).first,
              let first = AXHelpers.getChildren(menu).first else { return nil }
        return AXHelpers.getTitle(first)
    }

    /// A real left click, then the pointer goes back where it was.
    private static func click(at point: CGPoint) -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        let saved = CGEvent(source: nil)?.location
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                      mouseCursorPosition: point, mouseButton: .left) else { return false }
            event.post(tap: .cghidEventTap)
            usleep(40_000)
        }
        if let saved { CGWarpMouseCursorPosition(saved) }
        return true
    }

    private func createTrackStack(params: [String: String]) async -> ChannelResult {
        let kindLabel = params["kind"] == "summing" ? "Summing stack" : "Folder stack"
        let rows: [Int]
        switch await resolveTargets(params) {
        case .success(let resolved): rows = resolved
        case .failure(let failure): return .error(failure.message)
        }
        let stacksBefore = Self.stackRows()
        if let failure = await pressMenu(["Track", "Create Track Stack…"]) {
            return .error(failure)
        }
        // Logic 13 labels the choice "Folder stack"; earlier versions use "Folder Stack".
        var kind = await waitForDialogControl(role: kAXRadioButtonRole, label: kindLabel)
        if kind == nil {
            kind = await waitForDialogControl(role: kAXRadioButtonRole, label: kindLabel.capitalized)
        }
        guard let kind, AXHelpers.performAction(kind, kAXPressAction) else {
            await cancelDialog()
            return .error("The Create Track Stack dialog did not offer '\(kindLabel)'")
        }
        guard let create = await waitForDialogControl(role: kAXButtonRole, label: "Create"),
              AXHelpers.performAction(create, kAXPressAction) else {
            await cancelDialog()
            return .error("Could not press Create in the Create Track Stack dialog")
        }
        guard await waitForStackCount({ $0 > stacksBefore.count }) else {
            return .error("Logic did not create the track stack")
        }
        guard let stackIndex = SessionOrganizer.newStackRow(before: stacksBefore, after: Self.stackRows(), expected: rows.min()) else {
            return .error("Logic created a track stack but its row could not be found, so it was not named")
        }
        if let name = params["name"], !name.isEmpty {
            let renamed = await renameTrack(params: ["index": String(stackIndex), "name": name])
            guard renamed.isSuccess else {
                return .error("Created the stack at track \(stackIndex) but could not name it: \(renamed.message)")
            }
        }
        return encodeResult(StackResult(stackIndex: stackIndex, kind: kindLabel, tracks: rows, name: params["name"]))
    }

    /// A summing stack has its own audio channel strip, with a pan control; a
    /// folder stack's strip has only level controls (measured on Logic 13). Menu
    /// state was not a usable signal: it depended on the selection route.
    private func getStackKind(params: [String: String]) async -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'index' parameter")
        }
        let headers = AXLogicProElements.allTrackHeaders()
        guard headers.indices.contains(index), AXValueExtractors.isStackHeader(headers[index]) else {
            return .error("Track \(index) is not a track stack")
        }
        guard let (_, strips) = Self.alignedMixerStrips(headers) else {
            return .error("Show the Mixer in the main window (press X in Logic) so the stack type can be read")
        }
        let hasPan = AXHelpers.getChildren(strips[index]).contains { AXHelpers.getDescription($0) == AXLogicProElements.StripControl.pan }
        return .success("{\"index\":\(index),\"kind\":\"\(hasPan ? "summing" : "folder")\"}")
    }

    /// Close every open stack, so each stack's tracks show up as a gap in
    /// Logic's track numbers. The arrow ignores AXPress (measured on Logic 13),
    /// so this clicks it.
    private func closeStacks() async -> ChannelResult {
        var closed = 0
        for _ in 0..<100 {
            let open = AXLogicProElements.allTrackHeaders()
                .compactMap(AXValueExtractors.stackArrow)
                .first { (AXHelpers.getValue($0) as? NSNumber)?.intValue == 1 }
            guard let arrow = open else { return .success("{\"closed\":\(closed)}") }
            guard await ProcessUtils.ensureLogicFrontmost() else {
                return .error("Could not bring Logic Pro to the front to close a track stack")
            }
            // Some Logic versions close a stack on AXPress; Logic 13 needs a real click.
            AXHelpers.performAction(arrow, kAXPressAction)
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return .error("Cancelled") }
            if (AXHelpers.getValue(arrow) as? NSNumber)?.intValue == 1 {
                guard let frame = AXHelpers.frame(arrow), Self.click(at: CGPoint(x: frame.midX, y: frame.midY)) else {
                    return .error("Could not click a track stack's arrow")
                }
            }
            var shut = false
            for _ in 0..<20 where !shut {
                shut = (AXHelpers.getValue(arrow) as? NSNumber)?.intValue == 0
                if !shut {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return .error("Cancelled") }
                }
            }
            guard shut else { return .error("Clicked a track stack's arrow but the stack stayed open") }
            closed += 1
        }
        return .error("Could not close all track stacks")
    }

    private func flattenTrackStack(params: [String: String]) async -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'index' parameter")
        }
        guard let header = AXLogicProElements.findTrackHeader(at: index) else {
            return .error("Track at index \(index) not found")
        }
        guard AXValueExtractors.isStackHeader(header) else {
            return .error("Track \(index) is not a track stack")
        }
        if let failure = await selectTracks([index]) {
            return .error(failure)
        }
        let stacksBefore = Self.stackCount()
        if let failure = await pressMenu(["Track", "Flatten Stack"]) {
            return .error(failure)
        }
        guard await waitForStackCount({ $0 < stacksBefore }) else {
            return .error("Logic did not flatten the stack at track \(index)")
        }
        return .success("{\"flattened\":\(index)}")
    }

    private func setTrackToggle(
        params: [String: String], button buttonName: String, stateKey: String
    ) async -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'index' parameter")
        }
        guard let desired = params[stateKey].flatMap(Bool.init) else {
            return .error("Missing or invalid '\(stateKey)' parameter")
        }
        let finder: (Int) -> AXUIElement? = switch buttonName {
        case "Mute": AXLogicProElements.findTrackMuteButton
        case "Solo": AXLogicProElements.findTrackSoloButton
        case "Record": AXLogicProElements.findTrackArmButton
        default: { _ in nil }
        }
        guard let button = finder(index) else {
            return .error("Track \(index) has no \(buttonName) button. Logic hides it on some track types, and when the track header is too narrow to show it.")
        }
        // Only a value that is clearly on or off counts; anything else means "can't read it".
        let state = { () -> Bool? in
            AXValueExtractors.toggleState(AXHelpers.getValue(button))
        }
        // The button flips on each press, so press only when it isn't already in the requested state.
        guard let current = state() else {
            return .error("Cannot read \(buttonName) state on track \(index); not toggling blind")
        }
        let reply = { (changed: Bool) in
            ChannelResult.success("{\"track\":\(index),\"\(stateKey)\":\(desired),\"changed\":\(changed)}")
        }
        if current == desired { return reply(false) }
        guard await ProcessUtils.ensureLogicFrontmost() else {
            return .error("Could not bring Logic Pro to the front to press \(buttonName)")
        }
        // Logic 13 accepts AXPress on these buttons and ignores it, so a real click follows.
        AXHelpers.performAction(button, kAXPressAction)
        if await Self.waitForToggle(state, toBe: desired) { return reply(true) }
        // Click only when the button is still readable and still wrong, the call wasn't
        // cancelled, and nothing (a dialog, another app) covers the spot we would click.
        switch state() {
        case desired: return reply(true)
        case nil: return .error("Pressed \(buttonName) on track \(index); its state is now unknown")
        default: break
        }
        guard !Task.isCancelled else {
            return .error("Cancelled; \(buttonName) on track \(index) is still \(desired ? "off" : "on")")
        }
        guard let frame = AXHelpers.frame(button) else {
            return .error("Cannot locate \(buttonName) on track \(index) to click it")
        }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        guard Self.isOnTop(button, at: point) else {
            return .error("Something is covering \(buttonName) on track \(index); close it and try again")
        }
        guard Self.click(at: point) else {
            return .error("Could not click \(buttonName) on track \(index)")
        }
        if await Self.waitForToggle(state, toBe: desired) { return reply(true) }
        return .error("Clicked \(buttonName) on track \(index) but could not confirm it is \(desired ? "on" : "off"); read logic://tracks to check")
    }

    /// True when the element under `point` is `element` or one of its children.
    private static func isOnTop(_ element: AXUIElement, at point: CGPoint) -> Bool {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(
            AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit
        ) == .success else { return false }
        var current = hit
        for _ in 0..<6 {
            guard let node = current else { return false }
            if CFEqual(node, element) { return true }
            current = AXHelpers.getAttribute(node, kAXParentAttribute)
        }
        return false
    }

    private static func waitForToggle(_ state: () -> Bool?, toBe desired: Bool) async -> Bool {
        for _ in 0..<20 {
            if state() == desired { return true }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return false
    }

    /// Logic 13's track name field is read-only to Accessibility, so this uses
    /// Track > Rename Track, types into the field it opens, and reads the name back.
    private func renameTrack(params: [String: String]) async -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr),
              let name = params["name"], !name.isEmpty else {
            return .error("Missing 'index' or 'name' parameter")
        }
        if let failure = await selectTracks([index]) {
            return .error(failure)
        }
        var field: AXUIElement?
        if await pressMenu(["Track", "Rename Track"]) != nil {
            // Older Logic versions without Track > Rename Track let the name field be typed into.
            field = AXLogicProElements.findTrackNameField(trackIndex: index)
            field.map { AXHelpers.performAction($0, kAXPressAction) }
        }
        for _ in 0..<20 where field == nil {
            if let app = AXLogicProElements.appRoot(),
               let focused: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute),
               AXHelpers.getRole(focused) == kAXTextFieldRole {
                field = focused
            } else {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return .error("Cancelled") }
            }
        }
        guard let field else {
            return .error("Logic did not open a name field for track \(index)")
        }
        guard AXHelpers.setAttribute(field, kAXValueAttribute, name as CFTypeRef) else {
            return .error("Logic did not accept the new name for track \(index)")
        }
        AXHelpers.performAction(field, kAXConfirmAction)
        for _ in 0..<20 {
            if let header = AXLogicProElements.findTrackHeader(at: index),
               AXValueExtractors.extractTrackState(from: header, index: index).name == name {
                return encodeResult(["track": String(index), "name": name])
            }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { break }
        }
        return .error("Renamed track \(index) but Logic does not show the name '\(name)'")
    }

    // MARK: - Mixer

    private enum MixerTarget {
        case volume
        case pan
    }

    private func getMixerState() -> ChannelResult {
        guard let mixer = AXLogicProElements.getMixerArea() else {
            return getHeaderStrips()
        }
        let strips = AXHelpers.getChildren(mixer)
        let names = strips.map(AXLogicProElements.stripName)
        var channelStrips = strips.enumerated().map { index, strip in
            Self.channelStripState(for: strip, index: index)
        }
        // The Inspector shows plug-in names where the Mixer only has placeholders.
        for strip in AXLogicProElements.inspectorStrips() {
            let rows = names.indices.filter { names[$0] != nil && names[$0] == AXLogicProElements.stripName(strip) }
            guard rows.count == 1, let row = rows.first, channelStrips[row].plugins == nil else { continue }
            let detail = Self.channelStripState(for: strip, index: row)
            channelStrips[row].plugins = detail.plugins
            channelStrips[row].eqEnabled = detail.eqEnabled
        }
        return encodeResult(channelStrips)
    }

    /// With the Mixer closed, level and pan still show in the track headers, and the
    /// Inspector has the selected track's whole strip.
    private func getHeaderStrips() -> ChannelResult {
        let headers = AXLogicProElements.allTrackHeaders()
        guard !headers.isEmpty else { return .error("No mixer or track headers found — is a project open?") }
        let tracks = headers.enumerated().map { AXValueExtractors.extractTrackState(from: $1, index: $0) }
        let inspector = Self.inspectorStrip(for: tracks)
        return encodeResult(headers.enumerated().map { row, header in
            if let (selected, strip) = inspector, selected == row {
                var state = Self.channelStripState(for: strip, index: row)
                state.source = "inspector"
                return state
            }
            let level = AXValueExtractors.headerLevel(header)
            return ChannelStripState(
                trackIndex: row,
                name: tracks[row].name,
                volume: level.position.map {
                    MixerScale.normalizedFader(position: $0, range: level.range ?? 0...233)
                },
                volumeDb: level.db.map(MixerScale.formatDecibels),
                pan: level.pan,
                source: "track_header"
            )
        })
    }

    private func getChannelStrip(params: [String: String]) -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'index' parameter")
        }
        guard let mixer = AXLogicProElements.getMixerArea() else {
            return .error("Cannot locate mixer — is it visible?")
        }
        let strips = AXHelpers.getChildren(mixer)
        guard index >= 0 && index < strips.count else {
            return .error("Channel strip index \(index) out of range")
        }
        return encodeResult(Self.channelStripState(for: strips[index], index: index))
    }

    /// Read one channel strip. Shared by mixer.get_state and
    /// mixer.get_channel_strip so both resolve controls the same way.
    private static func channelStripState(for strip: AXUIElement, index: Int) -> ChannelStripState {
        let fader = AXLogicProElements.stripControl(
            strip, role: kAXSliderRole, description: AXLogicProElements.StripControl.volume
        )
        let panKnob = AXLogicProElements.stripControl(
            strip, role: kAXSliderRole, description: AXLogicProElements.StripControl.pan
        )
        let eqButton = AXLogicProElements.stripControl(
            strip, role: kAXButtonRole, description: AXLogicProElements.StripControl.eq
        )
        // Report in the units logic_mixer writes: volume 0-1 of the fader's travel
        // (plus Logic's dB readout), pan -1 (left) to 1 (right).
        let faderRange = fader.flatMap(AXSteppedSlider.range) ?? 0...233
        let children = AXHelpers.getChildren(strip)
        // Logic lists plug-in slots bottom to top; each inserted one is a group with a bypass box.
        let plugins = children.reversed().compactMap { slot -> (String, Bool)? in
            guard AXHelpers.getRole(slot) == kAXGroupRole,
                  let bypass = AXHelpers.findChild(of: slot, role: kAXCheckBoxRole, description: "bypass"),
                  let name = AXHelpers.getDescription(slot) else { return nil }
            return (name, AXValueExtractors.extractCheckboxState(bypass) ?? false)
        }
        // Logic 13's Mixer describes inserted plug-ins by slot kind only, and then also
        // reports them bypassed and the EQ off whatever their real state. Report
        // nothing rather than those placeholders.
        let readable = !plugins.contains { ["audio plug-in", "MIDI plug-in", "input"].contains($0.0) }
        let output = children.first {
            AXHelpers.getRole($0) == kAXButtonRole
                && (AXHelpers.getAttribute($0, kAXHelpAttribute) ?? "").hasPrefix("Output slot")
        }
        return ChannelStripState(
            trackIndex: index,
            name: AXHelpers.getDescription(strip),
            volume: fader.flatMap(AXSteppedSlider.rawValue).map {
                MixerScale.normalizedFader(position: $0, range: faderRange)
            },
            volumeDb: fader.flatMap { MixerScale.decibels(from: AXSteppedSlider.valueDescription($0)) }
                .map(MixerScale.formatDecibels),
            pan: panKnob.flatMap(AXSteppedSlider.rawValue).map { MixerScale.normalizedPan(position: $0) },
            output: output.flatMap(AXHelpers.getDescription),
            eqEnabled: !readable ? nil : eqButton.flatMap { AXHelpers.getAttribute($0, kAXValueAttribute) }.map { (value: String) in value == "on" },
            plugins: !readable ? nil : plugins.enumerated().map { PluginSlotState(index: $0, name: $1.0, isBypassed: $1.1) }
        )
    }

    private static let mixerClosedMessage =
        "Logic's Mixer is not open. Open it (press X in Logic) so its faders can be read and set."

    private func setMixerValue(params: [String: String], target: MixerTarget) -> ChannelResult {
        guard let indexStr = params["track"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'track' parameter")
        }
        guard let window = AXLogicProElements.mainWindow(),
              let mixer = AXLogicProElements.getMixerArea(in: window) else { return .error(Self.mixerClosedMessage) }
        guard let rail = AXLogicProElements.getTrackHeaders(in: window) else {
            return .error("Cannot locate Logic's track list")
        }
        let headers = AXLogicProElements.trackRows(of: rail)
        guard let binding = MixerStripTarget.track(
            index: index, trackNames: headers.map(AXValueExtractors.extractTrackName),
            stripNames: AXHelpers.getChildren(mixer).map(AXLogicProElements.stripName)
        ) else {
            return .error("Cannot match track \(index) to a unique mixer strip. Check logic://tracks and the Mixer in Tracks view.")
        }
        let header = headers[index]
        let name = "'\(binding.name)' (track \(index))"
        let description = target == .volume
            ? AXLogicProElements.StripControl.volume
            : AXLogicProElements.StripControl.pan
        let find = { () -> AXUIElement? in
            guard AXLogicProElements.isMainWindow(window) else { return nil }
            let rows = AXLogicProElements.trackRows(of: rail)
            guard rows.indices.contains(index), CFEqual(header, rows[index]),
                  AXValueExtractors.extractTrackName(from: header) == binding.name,
                  let strip = binding.resolve(in: AXHelpers.getChildren(mixer), name: AXLogicProElements.stripName)
            else { return nil }
            return AXLogicProElements.stripControl(strip, role: kAXSliderRole, description: description)
        }
        switch target {
        case .volume:
            return setFader(find: find, name: name, params: params)
        case .pan:
            guard let valueStr = params["value"], let value = Double(valueStr) else {
                return .error("Missing or invalid 'value' parameter")
            }
            guard let knob = find() else { return .error("\(name) has no pan control") }
            let position = MixerScale.panPosition(normalized: value)
            let control = AXSteppedSlider.control(
                find: find, range: AXSteppedSlider.range(of: knob) ?? MixerScale.panLeft...MixerScale.panRight
            )
            let outcome = SteppedControl.drive(to: position, control: control, policy: MixerScale.positionPolicy)
            return Self.mixerResult(outcome, what: "pan", name: name, target: position, format: {
                "\(Int($0)) (\(String(format: "%.2f", MixerScale.normalizedPan(position: $0))))"
            })
        }
    }

    /// Read a plug-in's controls, after setting any given in `settings` (a JSON object).
    private func usePlugin(params: [String: String]) async -> ChannelResult {
        guard let index = params["track"].flatMap(Int.init), let plugin = params["plugin"] else {
            return .error("track and plugin are required")
        }
        var settings: [(name: String, value: PluginWindow.Setting)] = []
        if let json = params["settings"] {
            guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  !object.isEmpty else { return .error("settings must be an object of parameter names and values") }
            for (name, value) in object.sorted(by: { $0.key < $1.key }) {
                guard let setting = PluginWindow.Setting.parse(value) else {
                    return .error("\(name) must be a number, \"on\" or \"off\". Nothing was changed.")
                }
                settings.append((name, setting))
            }
        }
        guard let header = AXLogicProElements.findTrackHeader(at: index) else {
            return .error("Track at index \(index) not found")
        }
        let track = AXValueExtractors.extractTrackName(from: header)
        if !AXValueExtractors.isRowSelected(header), let failure = await selectTracks([index]) {
            return .error(failure)
        }
        // The Inspector follows the selection a moment later.
        var strip: AXUIElement?
        for _ in 0..<20 {
            strip = AXLogicProElements.inspectorStrips().first
            if strip.flatMap(AXLogicProElements.stripName) == track { break }
            strip = nil
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard let strip else {
            return .error("The Inspector does not show '\(track)'. Open it (press I in Logic) and try again.")
        }
        let slots = PluginWindow.slots(on: strip)
        let wanted = params["slot"].flatMap(Int.init)
        let matches = slots.filter {
            $0.name.caseInsensitiveCompare(plugin) == .orderedSame && (wanted == nil || $0.position == wanted)
        }
        let listing = slots.map { "\($0.position): \($0.name)\(PluginWindow.isBypassed($0) == true ? " (off)" : "")" }.joined(separator: ", ")
        guard let slot = matches.first else {
            return .error("'\(track)' has no plug-in \(plugin) there. Its plug-ins: \(listing.isEmpty ? "none" : listing)")
        }
        guard matches.count == 1 else {
            return .error("'\(track)' has more than one \(plugin). Say which with slot. Its plug-ins: \(listing)")
        }

        if let wanted = params["bypass"].map({ $0 == "true" }) {
            guard await PluginWindow.setBypassed(wanted, slot) else { return .error("Logic did not turn \(slot.name) \(wanted ? "off" : "on")") }
        }
        let power = PluginWindow.isBypassed(slot).map { $0 ? "\nIt is OFF (bypassed), so it does nothing" : "\nIt is on" } ?? ""
        if params["bypass"] != nil, params["side_chain"] == nil, settings.isEmpty {
            return .success("\(slot.name) on '\(track)' (track \(index))\(power)")
        }
        var before = PluginWindow.windows(titled: track)
        var open = before.filter { PluginWindow.shows(slot.name, in: $0) }
        if !open.isEmpty, slots.filter({ $0.name == slot.name }).count > 1 {
            // Two of the same plug-in cannot be told apart by their windows, so start with none open.
            open.forEach(PluginWindow.close)
            for _ in 0..<40 {
                before = PluginWindow.windows(titled: track)
                open = before.filter { PluginWindow.shows(slot.name, in: $0) }
                if open.isEmpty { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard open.isEmpty else { return .error("An open \(slot.name) window of '\(track)' did not close. Nothing was changed.") }
        }
        let windowsBefore = PluginWindow.windows(titled: nil)
        var window = open.first
        if window == nil {
            guard let button = AXHelpers.findChild(of: slot.element, role: kAXButtonRole, description: "open") else {
                return .error("\(slot.name) cannot be opened")
            }
            AXHelpers.performAction(button, kAXPressAction)
            for _ in 0..<60 where window == nil {
                try? await Task.sleep(nanoseconds: 50_000_000)
                // A window whose Link button is on is reused, so it may be an old one showing the plug-in now.
                window = PluginWindow.windows(titled: track).first { candidate in
                    !before.contains { CFEqual($0, candidate) } || PluginWindow.shows(slot.name, in: candidate)
                }
            }
        }
        guard let window else { return .error("\(slot.name) did not open. Nothing was changed.") }
        // Leave a window the user had open as it was.
        let wasThere = windowsBefore.contains { CFEqual($0, window) }
        defer { if !wasThere { PluginWindow.close(window) } }

        var sideChain = ""
        if let source = params["side_chain"] {
            if let problem = PluginWindow.setSideChain(source, in: window) { return .error(problem) }
        }
        if let menu = PluginWindow.sideChainMenu(in: window) {
            sideChain = "\nSide Chain source: \((AXHelpers.getValue(menu) as? String) ?? "unknown")"
        }
        if params["side_chain"] != nil, settings.isEmpty {
            return .success("\(slot.name) on '\(track)' (track \(index))\(power)\(sideChain)")
        }
        var parameters = PluginWindow.parameters(in: window)
        var switchedView = false
        // Most plug-ins name few of their knobs in their own drawing (Compressor: one).
        // Channel EQ names them all, and its bands read better there.
        if parameters.count < 10, PluginWindow.controlsTable(in: window) == nil,
           PluginWindow.show(.controls, in: window) {
            switchedView = true
            var rows = 0
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard PluginWindow.controlsTable(in: window) != nil else { continue }
                let listed = PluginWindow.parameters(in: window)
                // The rows fill in one by one; go on once two looks agree.
                let settled = !listed.isEmpty && listed.count == rows
                rows = listed.count
                if settled {
                    parameters = listed
                    break
                }
            }
        }
        // Runs before the window closes.
        defer { if switchedView { _ = PluginWindow.show(.editor, in: window) } }
        guard !parameters.isEmpty else {
            return .error("\(slot.name) does not expose its controls to other apps. Nothing was changed.")
        }
        var targets: [(PluginWindow.Parameter, PluginWindow.Setting)] = []
        for (name, value) in settings {
            guard let match = parameters.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                return .error("\(slot.name) has no '\(name)'. Nothing was changed. It has: "
                    + parameters.prefix(80).map(\.name).joined(separator: ", "))
            }
            targets.append((match, value))
        }
        // Switches first: a band's values only matter once it is on.
        targets.sort { $0.0.kind == .toggle && $1.0.kind != .toggle }
        var done: [String] = []
        for (parameter, value) in targets {
            let was = PluginWindow.readout(parameter)
            if let problem = PluginWindow.apply(value, to: parameter) {
                return .error("\(problem). Now \(PluginWindow.readout(parameter)), was \(was)."
                    + (done.isEmpty ? "" : " Already changed: " + done.joined(separator: "; ")))
            }
            done.append("\(parameter.name): \(was) -> \(PluginWindow.readout(parameter))")
        }
        let heading = "\(slot.name) on '\(track)' (track \(index))"
        if !done.isEmpty { return .success("\(heading), read back from Logic: " + done.joined(separator: "; ") + power + sideChain) }
        let search = params["search"]
        let wantedParameters = parameters.filter { search == nil || $0.name.localizedCaseInsensitiveContains(search!) }
        guard !wantedParameters.isEmpty else {
            return .error("\(heading) has \(parameters.count) parameters, none with '\(search ?? "")' in its name")
        }
        let limit = 80
        let more = wantedParameters.count > limit
            ? "\n\(wantedParameters.count - limit) more; narrow them down with search" : ""
        return .success(heading + power + sideChain + "\n" + wantedParameters.prefix(limit).map {
            "\($0.name): \(PluginWindow.readout($0))"
        }.joined(separator: "\n") + more)
    }

    private func setMasterVolume(params: [String: String]) -> ChannelResult {
        guard let window = AXLogicProElements.mainWindow(),
              let mixer = AXLogicProElements.getMixerArea(in: window) else { return .error(Self.mixerClosedMessage) }
        let descriptions = AXHelpers.getChildren(mixer).map(AXHelpers.getDescription)
        guard let binding = MixerStripTarget.master(descriptions: descriptions) else {
            return .error("Cannot identify a unique Master or Stereo Out strip in the Mixer")
        }
        let find = { () -> AXUIElement? in
            guard AXLogicProElements.isMainWindow(window),
                  let strip = binding.resolve(in: AXHelpers.getChildren(mixer), name: AXHelpers.getDescription)
            else { return nil }
            return AXLogicProElements.stripControl(
                strip, role: kAXSliderRole, description: AXLogicProElements.StripControl.volume
            )
        }
        return setFader(find: find, name: binding.name, params: params)
    }

    /// Move a volume fader to `db` (Logic's own dB readout) or `value` (0-1 of its
    /// travel), stepping it and confirming each step by reading Logic back.
    private func setFader(
        find: @escaping () -> AXUIElement?, name: String, params: [String: String]
    ) -> ChannelResult {
        guard let fader = find() else { return .error("\(name) has no volume fader") }
        let positions = AXSteppedSlider.range(of: fader) ?? 0...233
        let summary = { (expected: Double) -> String? in
            guard let slider = find(), let position = AXSteppedSlider.rawValue(slider) else { return nil }
            let db = MixerScale.decibels(from: AXSteppedSlider.valueDescription(slider))
            guard (params["db"] == nil ? position : db) == expected else { return nil }
            let normalized = MixerScale.normalizedFader(position: position, range: positions)
            return "\(db.map(MixerScale.formatDecibels) ?? "? dB") (fader \(Int(position)) of "
                + "\(Int(positions.upperBound)), value \(String(format: "%.2f", normalized)))"
        }
        if let dbStr = params["db"] {
            guard let db = Double(dbStr), db.isFinite else { return .error("Invalid 'db' parameter") }
            let control = AXSteppedSlider.control(find: find, range: -Double.infinity...6) {
                MixerScale.decibels(from: AXSteppedSlider.valueDescription($0))
            }
            let outcome = SteppedControl.drive(to: db, control: control, policy: MixerScale.decibelPolicy)
            return Self.mixerResult(
                outcome, what: "volume", name: name, target: db, format: MixerScale.formatDecibels, shown: summary
            )
        }
        guard let valueStr = params["value"], let value = Double(valueStr) else {
            return .error("Missing 'value' (0.0-1.0) or 'db' parameter")
        }
        let position = MixerScale.faderPosition(normalized: value, range: positions)
        let control = AXSteppedSlider.control(find: find, range: positions)
        let outcome = SteppedControl.drive(to: position, control: control, policy: MixerScale.positionPolicy)
        return Self.mixerResult(
            outcome, what: "volume", name: name, target: position, format: { "fader \(Int($0))" }, shown: summary
        )
    }

    /// Success only when Logic's readback agrees; the message says what Logic shows.
    static func mixerResult(
        _ outcome: SteppedControl.Outcome, what: String, name: String, target: Double,
        format: (Double) -> String, shown: ((Double) -> String?)? = nil
    ) -> ChannelResult {
        switch outcome {
        case .reached(let value), .closest(let value):
            let level: String
            if let shown {
                guard let confirmed = shown(value) else {
                    return .error("Could not confirm the final \(what) of \(name). Check Logic before retrying.")
                }
                level = confirmed
            } else {
                level = format(value)
            }
            let detail = if case .closest = outcome { ", the nearest step to \(format(target))" } else { "" }
            return .success("Set \(what) of \(name) to \(level)\(detail) (read back from Logic)")
        case .failed(let failure):
            return .error(SteppedControl.message(
                for: failure, target: target, what: "\(what) on \(name)", format: format
            ))
        }
    }

    // MARK: - Project

    private func getProjectInfo() -> ChannelResult {
        guard let window = AXLogicProElements.mainWindow() else {
            return .error("Cannot locate Logic Pro main window")
        }
        let title = AXHelpers.getTitle(window) ?? "Unknown"
        var info = ProjectInfo()
        info.name = title
        info.lastUpdated = Date()
        return encodeResult(info)
    }

    // MARK: - JSON encoding

    private func encodeResult<T: Encodable>(_ value: T) -> ChannelResult {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(value)
            guard let json = String(data: data, encoding: .utf8) else {
                return .error("Failed to encode result to UTF-8")
            }
            return .success(json)
        } catch {
            return .error("JSON encoding failed: \(error.localizedDescription)")
        }
    }
}

private struct StackResult: Encodable {
    let stackIndex: Int
    let kind: String
    let tracks: [Int]
    let name: String?
}

private struct AXFailure: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

// MARK: - Errors

enum AccessibilityError: Error, CustomStringConvertible {
    case notTrusted

    var description: String {
        switch self {
        case .notTrusted:
            return "Process is not trusted for Accessibility. Add it in System Preferences > Privacy & Security > Accessibility."
        }
    }
}
