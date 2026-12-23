import MCP

public enum ServerInfo {
    public static let name = "logic-pro-mcp"
    public static let version = "0.2.3"
}

/// The 9 tools the server lists. Kept free of macOS frameworks so the Linux listing build shares them.
public enum LogicProTools {
    public static let all: [Tool] = [
        transport, organize, tracks, mixer, midi, edit, navigate, project, system,
    ]

    private static func schema(commands: [String], params: String) -> Value {
        [
            "type": "object",
            "properties": [
                "command": [
                    "type": "string",
                    "enum": .array(commands.map { .string($0) }),
                    "description": "The action to run.",
                ],
                "params": [
                    "type": "object",
                    "description": .string(params),
                ],
            ],
            "required": ["command"],
        ]
    }

    public static let transport = Tool(
        name: "logic_transport",
        title: "Logic Pro transport",
        description: """
            Start, stop and move the playhead in the open Logic Pro project: play, stop, record, \
            pause, rewind, fast_forward, toggle_cycle, toggle_metronome, toggle_count_in, \
            set_tempo, goto_position. record starts recording on armed tracks. \
            To read the current state without changing it, read the logic://transport/state resource. \
            Needs Logic Pro running on the same Mac.
            """,
        inputSchema: schema(
            commands: [
                "play", "stop", "record", "pause", "rewind", "fast_forward", "toggle_cycle",
                "toggle_metronome", "toggle_count_in", "set_tempo", "goto_position",
                "launch_scene", "launch_cell", "stop_cells",
            ],
            params: """
                set_tempo: {tempo: 20-999 BPM}. goto_position: {bar: 1+} or, while stopped, {position: "17.3.1.1"}. \
                launch_scene: {scene: 1+} and launch_cell: {scene, track: 0-based index} start cells of the Live \
                Loops grid. A track that played a cell keeps the regions of the song silent until stop_cells, which ends \
                all cells and gives the tracks back; list them with logic_edit list_cells. \
                Other commands take no params.
                """
        ),
        annotations: .init(destructiveHint: false, openWorldHint: false)
    )

    public static let organize = Tool(
        name: "logic_organize",
        title: "Organize a Logic Pro session",
        description: """
            Clean up every track in the open Logic Pro project in one call: tidy names (drops .wav, \
            underscores and " copy"), color each track by instrument group, and put each group of 2+ \
            tracks into a named track stack. Groups: vocals, drums, bass, guitars, keys, orchestral, \
            synths, fx, other ("other" is colored but never stacked). Use this for a whole session; \
            use logic_tracks for one track or a hand-picked set. Run with dry_run first on a new \
            session: it returns the plan and changes nothing. Then call again with dry_run: false. \
            Returns a text report of every rename, color and stack. Closes any open stacks first, \
            brings Logic to the front and clicks in it while it runs. If a rename, color or stack \
            step fails, it stops and reports what it already changed.
            """,
        inputSchema: [
            "type": "object",
            "properties": [
                "params": [
                    "type": "object",
                    "description": "All optional.",
                    "properties": [
                        "dry_run": ["type": "boolean", "description": "Return the plan without touching Logic. Default false."],
                        "rename": ["type": "boolean", "description": "Tidy track names. Default true."],
                        "color": ["type": "boolean", "description": "Color tracks by group. Default true."],
                        "stack": ["type": "boolean", "description": "Stack groups of 2+ tracks. Default true."],
                        "stack_kind": [
                            "type": "string", "enum": ["folder", "summing"],
                            "description": "folder (default) only groups tracks; summing also routes them to one bus.",
                        ],
                        "names": [
                            "type": "object", "additionalProperties": ["type": "string"],
                            "description": "Exact names for some tracks, keyed by 0-based track index: {\"3\": \"Kick In\"}.",
                        ],
                        "categories": [
                            "type": "object", "additionalProperties": ["type": "string"],
                            "description": "Fix a track's group, keyed by 0-based track index: {\"7\": \"fx\"}.",
                        ],
                        "colors": [
                            "type": "object", "additionalProperties": ["type": "integer"],
                            "description": "Palette swatch (1-96) per group: {\"drums\": 2}.",
                        ],
                    ],
                ],
            ],
        ],
        annotations: .init(destructiveHint: false, openWorldHint: false)
    )

    public static let tracks = Tool(
        name: "logic_tracks",
        title: "Logic Pro tracks",
        description: """
            Change single tracks or a chosen set of tracks in the open Logic Pro project: select, \
            create (audio, instrument, drummer), delete, duplicate, rename, mute, solo, \
            arm, set_color, automation (set_automation, read_automation, \
            write_automation, delete_automation), and track stacks (create_stack, flatten_stack, stack_add, stack_remove). \
            Track indexes are 0-based, top to bottom; read logic://tracks first to get them. To clean \
            up a whole session at once, use logic_organize instead. delete removes the track and its \
            regions. flatten_stack, stack_add and stack_remove refuse summing stacks, because \
            ungrouping one deletes its channel strip and plug-ins. Color and stack commands bring \
            Logic to the front.
            """,
        inputSchema: schema(
            commands: [
                "select", "create_audio", "create_instrument", "create_drummer", "delete", "duplicate", "rename", "mute", "solo", "arm", "set_color", "set_automation",
                "read_automation", "write_automation", "delete_automation", "create_stack",
                "flatten_stack", "stack_add", "stack_remove",
            ],
            params: """
                select: {index} or {name}. rename: {index, name}. mute/solo/arm: {index, enabled}. \
                duplicate: {index}. delete: {index, with_regions: true when the track has regions}. set_color: {indices: [Int], color: 1-96} (Logic's palette, \
                4 rows of 24, top-left is 1). set_automation: {index, mode: "read"|"touch"|"latch"}. \
                read_automation: {index}. write_automation: {index, name: "Volume" or "Pan", or parameter, \
                name and slot as get_parameters gives them, points: [{position: bar or \
                "bar.beat.division.tick", value: 0-1 as in get_parameters}]}: with Logic stopped, it draws up to \
                60 points without a sound; Logic connects them with lines, two points at one position make a \
                jump, what is outside the passage stays, and the track ends in Read mode. play: true records \
                the curve instead, playing the passage out loud once. delete_automation: {index, on: "strip"|"instrument"|insert number, name, from, to}. create_stack: {indices: [Int], kind: "folder"|"summing", \
                name?}. flatten_stack: {index} of the stack's main track. stack_add/stack_remove: \
                {stack, indices}. set_color and create_stack accept {use_selection: true} instead of \
                indices. create_* take no params.
                """
        ),
        annotations: .init(destructiveHint: true, openWorldHint: false)
    )

    public static let mixer = Tool(
        name: "logic_mixer",
        title: "Logic Pro mixer",
        description: """
            Set channel strip levels in the open Logic Pro project: set_volume, set_pan, \
            set_master_volume. Read and set the knobs of an inserted Logic plug-in such as Channel EQ \
            or Compressor: get_plugin, set_plugin. Read and set any plug-in, including third-party \
            instruments, without opening its window or bringing Logic to the front: get_parameters, \
            set_parameter. The same way, load or remove audio effects (set_insert), route and level \
            sends (set_send) and choose a track's output (set_output). set_insert replaces what is in \
            the slot, with its settings. Compare exported tracks for clashing frequencies: \
            analyze_stems. Track indexes are 0-based, as in logic://tracks, and change when \
            tracks are added, removed or stacked, so re-read them before retrying. Values are \
            absolute, not relative. To read current levels and plug-ins, read the logic://mixer \
            resource.
            """,
        inputSchema: schema(
            commands: [
                "set_volume", "set_pan", "set_master_volume", "get_plugin", "set_plugin", "get_parameters", "set_parameter", "set_insert", "set_send",
                "set_output", "get_levels", "analyze_stems",
            ],
            params: """
                set_volume: {track, db: -144 to 6} (Logic's dB readout) or {track, value: 0.0-1.0 of \
                the fader's travel; 0.74 is 0 dB}. set_pan: {track, value: -1.0 left to 1.0 right}. \
                set_master_volume: {db} or {value}. Shows Logic's Mixer briefly if it is closed. Each write is \
                read back from Logic; the result says the level Logic shows. get_plugin: {track, plugin: \
                name as Logic shows it, slot: 1-15 from the top, only when the same plug-in is there twice} \
                lists its parameters, 80 at most; add search: part of a name to narrow them. set_plugin: the same plus {settings: {"Low Cut": "on", \
                "Low Cut Frequency": 110}}, in the units get_plugin shows, with kHz as Hz and seconds as \
                milliseconds. Both select the track and briefly open the plug-in window; they need the \
                Inspector, not the Mixer. Menus are listed but cannot be set, except the side chain's source: add side_chain: \
                "Bus 3", a track's name or "Internal", with or without settings. bypass: true turns the plug-in off, false on. get_parameters: \
                {track, slot: 1-9 audio effect from the top, leave out for the instrument, first: 1, \
                count: 40, search: part of a name} numbers the parameters the plug-in offers for \
                automation; about 3 a second. set_parameter: {track, slot, parameter: number, name: \
                exactly as listed, and position: 0-1 of its range or value: the number Logic should \
                show}. set_insert: {track, slot: 1-9, plugin: name as Logic lists it, or "none"}. \
                set_send: {track, slot: 1-9, to: "Bus 3" or "none", db}, with to, db or both. set_output: \
                {track, to: "Bus 3", "Stereo Output" ...}. All of these select the track; the first use adds a virtual "Mackie Control" to \
                Logic's control surfaces. get_levels: {first_track: default 0, seconds: 0.5-30, default 2} listens to the meters \
                of eight channels and gives the highest level of each, 0 (silent) to 12 (full), 14 when clipping; \
                use it while Logic plays to find out what really sounds. Meters fall slowly, so 1 to 4 can be left over from before. analyze_stems: \
                {folder: path of audio files exported with File > Export > All Tracks as Audio Files, \
                start_bar, end_bar, tempo, beats_per_bar: default 4, lead_in_beats: beats in the files \
                before bar 1, default 0}; only reads the files.
                """
        ),
        annotations: .init(destructiveHint: true, openWorldHint: false)
    )

    public static let midi = Tool(
        name: "logic_midi",
        title: "Send MIDI to Logic Pro",
        description: """
            Write notes into the project with write_notes: it makes a new software instrument track \
            with one region holding exactly those notes, and brings Logic to the front for a few \
            seconds. list_regions, read_notes and edit_notes work on what is already in the project, \
            exactly and in the background. The other commands play live. \
            Send MIDI into Logic Pro through the server's virtual MIDI port: notes, chords, CC, \
            program change, pitch bend, aftertouch, SysEx, and MMC transport (mmc_play, mmc_stop, \
            mmc_record, mmc_locate). Logic plays or records it on the selected or record-armed \
            track. Use logic_transport for normal transport control; MMC is for setups that follow \
            MIDI Machine Control. To list ports, read logic://midi/ports.
            """,
        inputSchema: schema(
            commands: [
                "write_notes", "list_regions", "read_notes", "edit_notes", "send_note", "send_chord", "send_cc", "send_program_change", "send_pitch_bend",
                "send_aftertouch", "send_sysex", "create_virtual_port", "mmc_play", "mmc_stop",
                "mmc_record", "mmc_locate",
            ],
            params: """
                write_notes: {bar: where the region starts, name, notes: [{pitch: 0-127, start and \
                length in beats from the region's start, velocity: 1-127, default 100}], controls: \
                [{controller, value, start}]}; the result gives the new track's index. With track: 0-based index, the region goes onto that existing \
                track instead, if nothing is there yet. \
                read_notes: {region: name, track: 0-based index, region_start: bar}, whichever single \
                out one region. edit_notes: the same plus changes: [{position, pitch (velocity, length \
                if two notes share those), to: {position, pitch, velocity, length} or delete: true}] and \
                add: [{position, pitch, length, velocity}]. Positions are bar.beat.division.tick from 1 \
                ("17.1.1.1", or "17"), lengths bars.beats.divisions.ticks ("0.1.0.0" is a beat); a \
                division is normally a 16th of 240 ticks. The result shows each note before and after. \
                channel is 1-16 (default 1); other values are 0-127. send_note: {note, velocity, \
                channel, duration_ms: 0-10000}. send_chord: {notes: [Int], velocity, channel, \
                duration_ms}. send_cc: {controller, value, channel}. send_program_change: {program, \
                channel}. send_pitch_bend: {value: -8192 to 8191, channel}. send_aftertouch: {value, \
                channel}. send_sysex: {bytes: [Int]} or {data: "F0 ... F7"}. create_virtual_port: \
                {name}. mmc_locate: {time: "HH:MM:SS:FF"}.
                """
        ),
        annotations: .init(destructiveHint: false, openWorldHint: false)
    )

    public static let edit = Tool(
        name: "logic_edit",
        title: "Logic Pro editing",
        description: """
            Run Logic Pro's edit commands on whatever is selected in the open project: undo, redo, \
            cut, copy, paste, delete, select_all, split, join, quantize, bounce_in_place, duplicate. \
            set_loop_end instead takes a looped region by name and sets where its loop stops. \
            import_audio puts an audio file on an audio track. select_region, delete_region and export_region act on one region. warp \
            moves the hits of an audio region onto the grid with Logic's Flex Time, without changing \
            its pitch, or stretches it to whole bars; it turns Flex on for the whole track. \
            They act on the current selection and playhead, so select regions or tracks first \
            (logic_tracks select). duplicate selects everything, copies it and pastes at the playhead. \
            delete and cut remove the selection; undo reverses them.
            """,
        inputSchema: schema(
            commands: [
                "undo", "redo", "cut", "copy", "paste", "delete", "select_all", "split", "join",
                "quantize", "bounce_in_place", "set_loop_end", "import_audio", "select_region", "delete_region", "export_region", "warp", "duplicate",
                "list_cells", "add_cell", "delete_cell", "scene_to_tracks",
            ],
            params: """
                quantize: {value: "1/4", "1/8", "1/16" ...} (default "1/16"). set_loop_end: \
                {name, end_bar, end_beat: default 1, start_bar: when several regions share the name}. \
                import_audio: {path, track: 0-based index of an audio track, bar}. select_region/delete_region: {region: name, \
                track, region_start: bar}, whichever single out one region; with_automation: true also deletes the \
                track automation under it. export_region: the same plus folder, an existing empty one. warp: the same plus quantize: \
                "1/4", "1/16", "1/8 Triplet", "1/16 Swing C" or "off"; mode: "slicing" for drums, "rhythmic" for \
                guitar or keys, "monophonic" for one voice, "polyphonic" for a mix, "automatic" (default) or \
                "off"; fit_to_bar: true; follow_tempo: true to also let Logic guess the file's tempo. \
                add_cell: the same as select_region, copies the region into the Live Loops grid. delete_cell: \
                {scene: 1+, track}. scene_to_tracks: {scene, bar} copies what a scene holds into the song at that bar. Other commands take no params.
                """
        ),
        annotations: .init(destructiveHint: true, openWorldHint: false)
    )

    public static let navigate = Tool(
        name: "logic_navigate",
        title: "Logic Pro views and markers",
        description: """
            Change what the open Logic Pro project shows: toggle_view shows or hides the mixer, \
            piano roll, score, step editor, library, inspector or automation; zoom_to_fit fits the \
            whole project in the window; create_marker adds a marker at the playhead. To move the \
            playhead, use logic_transport goto_position.
            """,
        inputSchema: schema(
            commands: ["toggle_view", "zoom_to_fit", "create_marker"],
            params: """
                toggle_view: {view: "mixer"|"piano_roll"|"score"|"step_editor"|"library"|"inspector"|\
                "automation"}. create_marker: {name} (default "Marker"). zoom_to_fit takes no params.
                """
        ),
        annotations: .init(destructiveHint: false, openWorldHint: false)
    )

    public static let project = Tool(
        name: "logic_project",
        title: "Logic Pro projects",
        description: """
            Open, save and close Logic Pro projects and start or quit Logic: new, open, save, \
            save_as, export_tracks, close, launch, quit. open and save_as take a path to a .logicx project. \
            close and quit can leave Logic's save prompt open for the person at the Mac to answer. \
            To read the project name, sample rate and time signature, read logic://project/info.
            """,
        inputSchema: schema(
            commands: ["new", "open", "save", "save_as", "export_tracks", "close", "launch", "quit"],
            params: """
                open: {path} to an existing .logicx project. save_as: {path} ending in .logicx in an \
                existing folder. export_tracks: {folder: full path of an existing, empty folder} writes \
                every track as its own audio file with the settings last used in Logic's export \
                panel; compare them with logic_mixer analyze_stems. Other commands take no params.
                """
        ),
        annotations: .init(destructiveHint: true, openWorldHint: false)
    )

    public static let system = Tool(
        name: "logic_system",
        title: "Server health and help",
        description: """
            Check that the Logic Pro server can reach Logic, and get help: health (which control \
            channels work, cache age, whether Logic is running), permissions (macOS Accessibility \
            and Automation status), request_permissions (lets macOS ask the person at the Mac for the Automation permission), refresh_cache (marks the server active so its background reads of Logic speed up; it does not wait for a read), help (full param \
            docs for one tool). Call health or permissions first when other tools fail. Changes \
            nothing in Logic.
            """,
        inputSchema: schema(
            commands: ["health", "permissions", "request_permissions", "refresh_cache", "help"],
            params: """
                help: {category: "organize"|"transport"|"tracks"|"mixer"|"midi"|"edit"|"navigate"|\
                "project"|"system"}; leave it out for an overview. Other commands take no params.
                """
        ),
        annotations: .init(readOnlyHint: true, openWorldHint: false)
    )
}
