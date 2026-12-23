import Foundation

/// Routes tool operations to the appropriate channel with fallback chains.
///
/// Each tool operation has a primary channel and optional fallbacks.
/// If the primary channel fails or is unavailable, the router tries
/// each fallback in order.
actor ChannelRouter {
    private var channels: [ChannelID: any Channel] = [:]

    /// Static routing table: operation → ordered list of channels to try.
    /// Operations are prefixed by category (e.g., "transport.play", "track.mute").
    private static let routingTable: [String: [ChannelID]] = [
        // Transport — Accessibility first: it presses Logic's own buttons and reads
        // their state back. MMC is sent blind and Logic ignores it unless set up to
        // receive it, so it is only a fallback (reported unverified).
        "transport.play":             [.accessibility, .coreMIDI, .cgEvent, .appleScript],
        "transport.stop":             [.accessibility, .coreMIDI, .cgEvent, .appleScript],
        "transport.record":           [.accessibility, .coreMIDI, .cgEvent, .appleScript],
        "transport.pause":            [.coreMIDI, .cgEvent, .appleScript],
        "transport.rewind":           [.coreMIDI, .cgEvent],
        "transport.fast_forward":     [.coreMIDI, .cgEvent],
        "transport.toggle_cycle":     [.mackie, .cgEvent, .accessibility],
        "transport.toggle_metronome": [.mackie, .cgEvent, .accessibility],
        // Accessibility only: it reads the tempo back. OSC is fire-and-forget and
        // Logic ignores it unless set up as an OSC control surface, yet the send "succeeds".
        "transport.set_tempo":        [.accessibility],
        "transport.get_state":        [.accessibility],
        "transport.goto_position":    [.mackie],

        // Track state reading
        "track.get_tracks":           [.accessibility],
        "track.get_selected":         [.accessibility],

        // Track mutation — AX click, fallback to keyboard
        "track.select":               [.accessibility],
        "track.create_audio":         [.cgEvent, .accessibility],
        "track.create_instrument":    [.cgEvent, .accessibility],
        "track.create_drummer":       [.cgEvent, .accessibility],
        "track.create_external_midi": [.cgEvent, .accessibility],
        "track.delete":               [.accessibility],
        "track.rename":               [.accessibility],
        "track.set_mute":             [.accessibility],
        "track.set_solo":             [.accessibility],
        "track.set_arm":              [.accessibility],
        "track.duplicate":            [.cgEvent],
        "track.set_color":            [.accessibility],
        "track.create_stack":         [.accessibility],
        "track.flatten_stack":        [.accessibility],
        "track.get_stack_kind":       [.accessibility],
        "track.close_stacks":         [.accessibility],

        // Mixer — Accessibility only: it reads every write back. OSC sends are
        // fire-and-forget and Logic ignores them unless set up as an OSC control surface.
        "mixer.get_state":            [.accessibility],
        "mixer.set_volume":           [.accessibility],
        "mixer.set_pan":              [.accessibility],
        "mixer.get_plugin":           [.accessibility],
        "mixer.set_plugin":           [.accessibility],
        "mixer.set_send":             [.accessibility],
        "mixer.set_output":           [.accessibility],
        "mixer.set_input":            [.accessibility],
        "mixer.get_channel_strip":    [.accessibility],
        "mixer.set_master_volume":    [.accessibility],
        "mixer.set_output_volume":    [.accessibility],
        "mixer.get_bus_routing":      [.accessibility],
        "mixer.toggle_eq":            [.accessibility],
        "mixer.reset_strip":          [.accessibility],

        // MIDI — CoreMIDI only
        "midi.send_note":             [.coreMIDI],
        "midi.send_chord":            [.coreMIDI],
        "midi.send_cc":               [.coreMIDI],
        "midi.send_program_change":   [.coreMIDI],
        "midi.send_pitch_bend":       [.coreMIDI],
        "midi.send_aftertouch":       [.coreMIDI],
        "midi.send_sysex":            [.coreMIDI],
        "midi.list_ports":            [.coreMIDI],
        "midi.create_virtual_port":   [.coreMIDI],

        // MMC
        "mmc.play":                   [.coreMIDI],
        "mmc.stop":                   [.coreMIDI],
        "mmc.record_strobe":          [.coreMIDI],
        "mmc.record_exit":            [.coreMIDI],
        "mmc.locate":                 [.coreMIDI],
        "mmc.pause":                  [.coreMIDI],

        // Navigation — keyboard primary, AX menu fallback
        "nav.goto_bar":               [.cgEvent, .accessibility],
        "nav.goto_marker":            [.cgEvent, .accessibility],
        "nav.create_marker":          [.cgEvent],
        "nav.delete_marker":          [.cgEvent, .accessibility],
        "nav.rename_marker":          [.accessibility],
        "nav.get_markers":            [.accessibility],
        "nav.zoom_to_fit":            [.cgEvent],
        "nav.set_zoom_level":         [.cgEvent],

        // Editing — keyboard primary
        "edit.undo":                  [.cgEvent, .accessibility],
        "edit.redo":                  [.cgEvent, .accessibility],
        "edit.cut":                   [.cgEvent],
        "edit.copy":                  [.cgEvent],
        "edit.paste":                 [.cgEvent],
        "edit.delete":                [.cgEvent],
        "edit.select_all":            [.cgEvent],
        "edit.split":                 [.cgEvent],
        "edit.join":                  [.cgEvent, .accessibility],
        "edit.quantize":              [.cgEvent, .accessibility],
        "edit.bounce_in_place":       [.cgEvent, .accessibility],
        "edit.normalize":             [.cgEvent, .accessibility],

        // Project — AppleScript for lifecycle, keyboard for save/bounce
        "project.new":                [.appleScript],
        "project.open":               [.appleScript],
        "project.save":               [.cgEvent, .appleScript],
        "project.save_as":            [.appleScript],
        "project.close":              [.cgEvent, .appleScript],
        "project.get_info":           [.accessibility],
        "project.bounce":             [.cgEvent, .accessibility],
        "project.is_running":         [],  // No channel needed — pure process check

        // Views — keyboard toggle
        "view.toggle_mixer":          [.cgEvent, .accessibility],
        "view.toggle_piano_roll":     [.cgEvent, .accessibility],
        "view.toggle_score_editor":   [.cgEvent, .accessibility],
        "view.toggle_step_editor":    [.cgEvent, .accessibility],
        "view.toggle_library":        [.cgEvent, .accessibility],
        "view.toggle_inspector":      [.cgEvent, .accessibility],

        // Regions
        "region.get_regions":         [.accessibility],
        "region.write_notes":         [.accessibility],
        "region.import_audio":        [.accessibility],
        "cells.list":                [.accessibility],
        "cells.launch":              [.accessibility],
        "cells.stop":                [.accessibility],
        "cells.delete":              [.accessibility],
        "cells.place":              [.accessibility],
        "cells.add":                 [.accessibility],
        "region.warp":                [.accessibility],
        "region.delete_one":          [.accessibility],
        "region.export":              [.accessibility],
        "region.select_one":          [.accessibility],
        "region.cut":                 [.accessibility],
        "region.paste":               [.accessibility],
        "region.list":                [.accessibility],
        "region.read_notes":          [.accessibility],
        "region.edit_notes":          [.accessibility],
        "automation.read_points":     [.accessibility],
        "automation.draw":            [.mackie],
        "automation.check":           [.mackie],
        "automation.show":            [.accessibility],
        "automation.delete_points":   [.accessibility],
        "automation.write_points":    [.mackie],
        "project.export_tracks":      [.accessibility],
        "region.select":              [.accessibility],
        "region.loop":                [.accessibility, .cgEvent],
        "region.set_loop_end":        [.accessibility],
        "region.set_name":            [.accessibility],
        "region.move":                [.accessibility],
        "region.resize":              [.accessibility],

        // Plugins
        "plugin.list":                [.accessibility],
        "plugin.insert":              [.accessibility],
        "plugin.bypass":              [.accessibility],
        "plugin.remove":              [.accessibility],

        // Any plug-in's parameters, through the virtual Mackie Control
        "surface.select":             [.mackie],
        "surface.get_parameters":     [.mackie],
        "surface.set_parameter":      [.mackie],
        "surface.set_insert":         [.mackie],
        "surface.levels":             [.mackie],
        "surface.set_send":           [.mackie],
        "surface.set_output":         [.mackie],

        // Automation
        "automation.get_mode":        [.accessibility],
        "automation.set_mode":        [.mackie],
        "automation.toggle_view":     [.cgEvent, .accessibility],
        "automation.get_parameter":   [.accessibility],

        // System — no channel needed
        "system.health":              [],
        "system.cache_state":         [],
        "system.refresh":             [],
        "system.permissions":         [],
    ]

    // MARK: - Lifecycle

    func register(_ channel: any Channel) {
        channels[channel.id] = channel
    }

    func startAll() async {
        for (id, channel) in channels {
            do {
                try await channel.start()
                Log.info("Channel \(id.rawValue) started", subsystem: "router")
            } catch {
                Log.warn("Channel \(id.rawValue) failed to start: \(error)", subsystem: "router")
            }
        }
    }

    func stopAll() async {
        for (_, channel) in channels {
            await channel.stop()
        }
    }

    // MARK: - Routing

    /// Route an operation through its fallback chain.
    /// Returns the result from the first channel that succeeds.
    func route(operation: String, params: [String: String] = [:]) async -> ChannelResult {
        guard let chain = Self.routingTable[operation] else {
            return .error("Unknown operation: \(operation)")
        }

        // Operations with empty chain don't need a channel
        if chain.isEmpty {
            return .success("No channel required for \(operation)")
        }

        var lastError: String = "No channels available"

        for channelID in chain {
            guard let channel = channels[channelID] else {
                Log.debug("Channel \(channelID.rawValue) not registered, skipping", subsystem: "router")
                continue
            }

            let health = await channel.healthCheck()
            guard health.available else {
                Log.debug("Channel \(channelID.rawValue) unhealthy: \(health.detail), trying next", subsystem: "router")
                lastError = "Channel \(channelID.rawValue): \(health.detail)"
                continue
            }

            let result = await channel.execute(operation: operation, params: params)
            switch result {
            case .success:
                Log.debug("\(operation) succeeded via \(channelID.rawValue)", subsystem: "router")
                return result
            case .unverified:
                Log.debug("\(operation) was sent via \(channelID.rawValue) without Logic readback", subsystem: "router")
                return result
            case .terminalError:
                Log.debug("\(operation) cannot be retried safely after \(channelID.rawValue), stopping retries", subsystem: "router")
                return result
            case .error(let msg):
                Log.debug("\(operation) failed via \(channelID.rawValue): \(msg), trying next", subsystem: "router")
                lastError = msg
            }
        }

        return .error("All channels exhausted for \(operation). Last error: \(lastError)")
    }

    /// Moves the playhead to the start of a position's bar. Logic adds events at the playhead, and one
    /// that stands between two ticks would leave them there too.
    func goToBar(of position: String) async -> String? {
        let bar = EventList.segments(position, fill: 1)?.first ?? 1
        let moved = await route(operation: "transport.goto_position", params: ["position": "\(bar).1.1.1"])
        guard case .success = moved else { return "Could not confirm that the playhead is at bar \(bar), so nothing was changed" }
        return nil
    }

    /// Selects a track with the control surface, which works while Logic is in the background,
    /// and confirms it with the track list. Falls back to `track.select`.
    func selectTrack(_ index: Int) async -> ChannelResult {
        let params = ["index": String(index)]
        if await route(operation: "surface.select", params: params).isSuccess {
            for _ in 0..<10 {
                let selected = await route(operation: "track.get_selected")
                if let track = try? JSONDecoder().decode(SelectedTrack.self, from: Data(selected.message.utf8)),
                   track.id == index { return .success(selected.message) }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        return await route(operation: "track.select", params: params)
    }

    private struct SelectedTrack: Decodable { let id: Int }

    /// Get health status for all registered channels.
    func healthReport() async -> [ChannelID: ChannelHealth] {
        var report: [ChannelID: ChannelHealth] = [:]
        for (id, channel) in channels {
            report[id] = await channel.healthCheck()
        }
        return report
    }
}
