package.path = "./?.lua;" .. package.path

local Core = require("song_scheduler_core")
local Adapter = require("song_scheduler_reaper")
local Helpers = require("song_scheduler_ui_helpers")
local Manifest = require("song_scheduler_manifest")

local passed = 0
local failed = 0

local function assert_equal(actual, expected, message)
    if actual ~= expected then
        error(message or string.format("Expected %s, got %s", tostring(expected), tostring(actual)))
    end
end

local function assert_contains(value, fragment)
    if not value or not string.find(value, fragment, 1, true) then
        error(string.format("Expected '%s' to contain '%s'", tostring(value), fragment))
    end
end

local function new_adapter(api)
    return Adapter.new(api, Core, {
        red = 101,
        green = 202,
        blue = 303,
        yellow = 404,
        white = 505,
    })
end

local function test_duplicate_song_tracks_are_rejected()
    local tracks = {
        { name = "SONG" },
        { name = "SONG" },
    }
    local api = {
        CountTracks = function()
            return #tracks
        end,
        GetTrack = function(_, index)
            return tracks[index + 1]
        end,
        GetTrackName = function(track)
            return true, track.name
        end,
    }

    local track, error_message = new_adapter(api):find_song_track(0)
    assert_equal(track, nil)
    assert_contains(error_message, "more than one")
end

local function test_semantic_green_marker_is_accepted()
    local item = { position = 0, length = 300 }
    local api = {
        EnumProjectMarkers3 = function(_, index)
            if index == 0 then
                return 1, false, 0, 0, "S01", 1, 0x1000000 | 303
            end
            return 0, false, 0, 0, "", 0, 0
        end,
        ColorFromNative = function(color)
            assert_equal(color, 303)
            return 20, 230, 40
        end,
        CountTrackMediaItems = function()
            return 1
        end,
        GetTrackMediaItem = function()
            return item
        end,
        GetMediaItemInfo_Value = function(_, parameter)
            return parameter == "D_POSITION" and item.position or item.length
        end,
    }

    local state, error_message = new_adapter(api):read_append_state(0, {}, 600)
    assert_equal(error_message, nil)
    assert_equal(state.start_number, 2)
    assert_equal(state.start_color, "red")
end

local function test_apply_queue_waits_for_one_render_frame()
    local preview = { schedule = { "S01" } }
    local state = { applying = false, pending_apply = nil }

    assert_equal(Helpers.queue_apply(state, preview, "append"), true)
    assert_equal(state.applying, true)
    assert_equal(Helpers.queue_apply(state, preview, "rebuild"), false)
    assert_equal(Helpers.take_pending_apply(state), nil)

    local pending = Helpers.take_pending_apply(state)
    assert_equal(pending.preview, preview)
    assert_equal(pending.mode, "append")
    assert_equal(state.pending_apply, nil)
end

local function test_transaction_preserves_prior_undo_when_nothing_changed()
    local current_undo = "Previous edit"
    local undo_count = 0
    local api = {
        Undo_CanUndo2 = function()
            return current_undo
        end,
        Undo_BeginBlock2 = function()
        end,
        PreventUIRefresh = function()
        end,
        PCM_Source_CreateFromFile = function()
            return nil
        end,
        Undo_EndBlock2 = function(_, description)
            if description ~= "Failed song scheduling" then
                current_undo = description
            end
        end,
        Undo_DoUndo2 = function()
            undo_count = undo_count + 1
            return 1
        end,
        UpdateArrange = function()
        end,
    }
    local schedule = {
        {
            path = "missing.wav",
            name = "missing.wav",
            duration = 300,
            position = 0,
            marker_name = "S01",
            color_name = "red",
            slots = 1,
        },
    }

    local result, error_message = new_adapter(api):apply_transaction(0, {}, schedule, "append", 600)
    assert_equal(result, nil)
    assert_contains(error_message, "No partial changes")
    assert_equal(undo_count, 0)
end

local function test_entry_script_compiles()
    local chunk, error_message = loadfile("Reaper-song-scheduler.lua")
    assert_equal(type(chunk), "function", error_message)
end

local function test_legacy_file_dialog_is_used_when_modern_api_is_unavailable()
    local received_title = nil
    local api = {
        GetUserFileNameForRead = function(_, title)
            received_title = title
            return true, "C:\\Audio\\song.wav"
        end,
    }

    local paths, error_message = Helpers.choose_audio_paths(
        api,
        "Select audio files",
        "",
        "Audio files|*.wav"
    )

    assert_equal(error_message, nil)
    assert_equal(received_title, "Select audio files")
    assert_equal(#paths, 1)
    assert_equal(paths[1], "C:\\Audio\\song.wav")
end

local function test_file_dialog_errors_are_returned_instead_of_raised()
    local api = {
        GetUserFileNameForRead = function()
            error("dialog failure")
        end,
    }

    local call_ok, paths, error_message = pcall(
        Helpers.choose_audio_paths,
        api,
        "Select audio files",
        "",
        "Audio files|*.wav"
    )

    assert_equal(call_ok, true)
    assert_equal(paths, nil)
    assert_contains(error_message, "Could not open the file picker")
    assert_contains(error_message, "dialog failure")
end

local function test_manifest_parser_preserves_empty_fields()
    local text = table.concat({
        "order\tday\tperformance\tartist\tkey\tmarker\tsong\tsong_en\tpath\tstatus\tdetail",
        "1\tD1\tD1-1\tArtist A\tD1-1:S01\tS01\tSong A\tSong A\tC:\\Audio\\song-a.wav\tMATCHED\t",
        "2\tD1\tD1-1\tArtist A\tD1-1:S02+S03\tS02+S03\tSong B\tSong B\t\tMISSING\tNot delivered",
    }, "\n")

    local entries, error_message = Manifest.parse_tsv(text)
    assert_equal(error_message, nil)
    assert_equal(#entries, 2)
    assert_equal(entries[1].order, 1)
    assert_equal(entries[2].key, "D1-1:S02+S03")
    assert_equal(entries[2].path, "")
    assert_equal(entries[2].status, "MISSING")
end

local function test_manifest_parser_rejects_duplicate_keys()
    local text = table.concat({
        "order\tday\tperformance\tartist\tkey\tmarker\tsong\tsong_en\tpath\tstatus\tdetail",
        "1\tD1\tD1-1\tArtist A\tD1-1:S01\tS01\tSong A\tSong A\tC:\\Audio\\a.wav\tMATCHED\t",
        "2\tD1\tD1-1\tArtist A\tD1-1:S01\tS02\tSong B\tSong B\tC:\\Audio\\b.wav\tMATCHED\t",
    }, "\n")

    local entries, error_message = Manifest.parse_tsv(text)
    assert_equal(entries, nil)
    assert_contains(error_message, "duplicate")
end

local function test_manifest_parser_rejects_malformed_rows()
    local text = table.concat({
        "order\tday\tperformance\tartist\tkey\tmarker\tsong\tsong_en\tpath\tstatus\tdetail",
        "1\tD1\tD1-1\tArtist A",
    }, "\n")

    local entries, error_message = Manifest.parse_tsv(text)
    assert_equal(entries, nil)
    assert_contains(error_message, "columns")
end

local function test_manifest_schedule_uses_day_palettes_and_resets_markers()
    local entries = {
        {
            order = 1,
            day = "D1",
            performance = "D1-1",
            artist = "Artist A",
            key = "D1-1:S00",
            marker = "S00",
            song = "Intro",
            path = "a.wav",
            status = "MATCHED",
            duration = 600,
        },
        {
            order = 2,
            day = "D1",
            performance = "D1-2",
            artist = "Artist B",
            key = "D1-2:S01",
            marker = "S01",
            song = "Song B",
            path = "b.wav",
            status = "MATCHED",
            duration = 600.001,
        },
        {
            order = 3,
            day = "D2",
            performance = "D2-1",
            artist = "Artist C",
            key = "D2-1:S01",
            marker = "S01",
            song = "Song C",
            path = "c.wav",
            status = "MATCHED",
            duration = 500,
        },
        {
            order = 4,
            day = "D2",
            performance = "D2-2",
            artist = "Artist D",
            key = "D2-2:S02+S03",
            marker = "S02+S03",
            song = "Medley",
            path = "",
            status = "MISSING",
            duration = nil,
        },
    }

    local schedule, error_message = Core.build_manifest_schedule(entries)
    assert_equal(error_message, nil)
    assert_equal(#schedule, 4)
    assert_equal(schedule[1].marker_name, "S00")
    assert_equal(schedule[1].color_name, "red")
    assert_equal(schedule[1].is_group_start, true)
    assert_equal(schedule[1].group_marker_name, "Artist A")
    assert_equal(schedule[1].slots, 1)
    assert_equal(schedule[1].position, 0)
    assert_equal(schedule[2].color_name, "green")
    assert_equal(schedule[2].is_group_start, true)
    assert_equal(schedule[2].slots, 2)
    assert_equal(schedule[2].position, 600)
    assert_equal(schedule[3].marker_name, "S01")
    assert_equal(schedule[3].color_name, "blue")
    assert_equal(schedule[3].is_group_start, true)
    assert_equal(schedule[3].position, 1800)
    assert_equal(schedule[4].marker_name, "S02+S03")
    assert_equal(schedule[4].color_name, "yellow")
    assert_equal(schedule[4].is_group_start, true)
    assert_equal(schedule[4].slots, 1)
    assert_equal(schedule[4].position, 2400)
end

local function test_manifest_schedule_marks_only_first_row_of_performance()
    local entries = {
        {
            order = 1,
            day = "D1",
            performance = "D1-1",
            artist = "Artist A",
            key = "D1-1:S01",
            marker = "S01",
            song = "Song A",
            path = "a.wav",
            status = "MATCHED",
            duration = 300,
        },
        {
            order = 2,
            day = "D1",
            performance = "D1-1",
            artist = "Artist A",
            key = "D1-1:S02",
            marker = "S02",
            song = "Song B",
            path = "b.wav",
            status = "MATCHED",
            duration = 300,
        },
    }

    local schedule, error_message = Core.build_manifest_schedule(entries)
    assert_equal(error_message, nil)
    assert_equal(schedule[1].is_group_start, true)
    assert_equal(schedule[1].group_marker_name, "Artist A")
    assert_equal(schedule[2].is_group_start, false)
    assert_equal(schedule[2].group_marker_name, nil)
end

local function test_manifest_schedule_rejects_matched_entry_without_duration()
    local schedule, error_message = Core.build_manifest_schedule({
        {
            order = 1,
            day = "D1",
            performance = "D1-1",
            key = "D1-1:S01",
            marker = "S01",
            path = "a.wav",
            status = "MATCHED",
        },
    })

    assert_equal(schedule, nil)
    assert_contains(error_message, "duration")
end

local function test_manifest_probe_marks_unreadable_media()
    local destroyed = 0
    local api = {
        PCM_Source_CreateFromFile = function(path)
            if path == "valid.wav" then
                return { path = path }
            end
            return nil
        end,
        GetMediaSourceLength = function()
            return 601, false
        end,
        PCM_Source_Destroy = function()
            destroyed = destroyed + 1
        end,
    }
    local entries = {
        { key = "A", path = "valid.wav", status = "MATCHED", detail = "" },
        { key = "B", path = "invalid.wav", status = "MATCHED", detail = "" },
        { key = "C", path = "", status = "MISSING", detail = "Not delivered" },
    }

    local probed, error_message = new_adapter(api):probe_manifest_entries(entries)
    assert_equal(error_message, nil)
    assert_equal(probed[1].duration, 601)
    assert_equal(probed[1].status, "MATCHED")
    assert_equal(probed[2].duration, nil)
    assert_equal(probed[2].status, "UNREADABLE")
    assert_contains(probed[2].detail, "could not open")
    assert_equal(probed[3].status, "MISSING")
    assert_equal(destroyed, 1)
end

local function test_append_requires_an_exact_existing_prefix()
    local adapter = new_adapter({})
    local schedule = {
        {
            key = "A",
            marker_name = "S01",
            position = 0,
            slots = 1,
            status = "MATCHED",
            is_group_start = true,
        },
        {
            key = "B",
            marker_name = "S02",
            position = 600,
            slots = 1,
            status = "MISSING",
            is_group_start = false,
        },
        {
            key = "C",
            marker_name = "S03",
            position = 1200,
            slots = 1,
            status = "MATCHED",
            is_group_start = true,
        },
    }

    local start_index, error_message = adapter:validate_append({
        schema_version = 2,
        entries = {
            {
                key = "A",
                marker = "S01",
                position = 0,
                slots = 1,
                status = "MATCHED",
                group_marker_id = 21,
            },
            { key = "B", marker = "S02", position = 600, slots = 1, status = "MISSING" },
        },
    }, schedule)
    assert_equal(error_message, nil)
    assert_equal(start_index, 3)

    local invalid_index, invalid_error = adapter:validate_append({
        schema_version = 2,
        entries = {
            {
                key = "A",
                marker = "S01",
                position = 0,
                slots = 1,
                status = "MATCHED",
                group_marker_id = 21,
            },
            { key = "X", marker = "S02", position = 600, slots = 1, status = "MISSING" },
        },
    }, schedule)
    assert_equal(invalid_index, nil)
    assert_contains(invalid_error, "Rebuild")

    local missing_index, missing_error = adapter:validate_append(nil, schedule)
    assert_equal(missing_index, nil)
    assert_contains(missing_error, "metadata")

    local legacy_index, legacy_error = adapter:validate_append({
        schema_version = 1,
        entries = {
            { key = "A", marker = "S01", position = 0, slots = 1, status = "MATCHED" },
        },
    }, schedule)
    assert_equal(legacy_index, nil)
    assert_contains(legacy_error, "group markers")
end

local function test_scheduler_state_round_trip()
    local saved_value = nil
    local api = {
        SetProjExtState = function(_, section, key, value)
            assert_equal(section, "REAPER_SONG_SCHEDULER")
            assert_equal(key, "state")
            saved_value = value
            return #value
        end,
        GetProjExtState = function(_, section, key)
            assert_equal(section, "REAPER_SONG_SCHEDULER")
            assert_equal(key, "state")
            return saved_value and 1 or 0, saved_value or ""
        end,
    }
    local adapter = new_adapter(api)
    local schedule = {
        {
            key = "D1-1:S01",
            marker_name = "S01",
            position = 0,
            slots = 2,
            status = "MATCHED",
            marker_id = 7,
            group_marker_id = 70,
        },
        {
            key = "D1-1:S02",
            marker_name = "S02",
            position = 1200,
            slots = 1,
            status = "MISSING",
            marker_id = 8,
        },
    }

    local saved, save_error = adapter:write_scheduler_state(0, schedule, "C:\\show\\songs.xlsx")
    assert_equal(save_error, nil)
    assert_equal(saved, true)

    local state, read_error = adapter:read_scheduler_state(0)
    assert_equal(read_error, nil)
    assert_equal(state.schema_version, 2)
    assert_equal(state.source_path, "C:\\show\\songs.xlsx")
    assert_equal(#state.entries, 2)
    assert_equal(state.entries[1].group_marker_id, 70)
    assert_equal(state.entries[2].status, "MISSING")
    assert_equal(state.entries[2].marker_id, 8)
end

local function test_scheduler_state_reads_schema_one()
    local api = {
        GetProjExtState = function()
            return 1, table.concat({
                "schema\t1",
                "source\tC:\\show\\songs.xlsx",
                "entry\tA\t0\t1\tS01\tMATCHED\t7",
            }, "\n")
        end,
    }

    local state, error_message = new_adapter(api):read_scheduler_state(0)
    assert_equal(error_message, nil)
    assert_equal(state.schema_version, 1)
    assert_equal(state.entries[1].marker_id, 7)
    assert_equal(state.entries[1].group_marker_id, nil)
end

local function test_manifest_apply_creates_status_markers_without_media_items()
    local created_items = 0
    local marker_names = {}
    local marker_colors = {}
    local tagged_key = nil
    local api = {
        PCM_Source_CreateFromFile = function()
            return {}
        end,
        PCM_Source_Destroy = function()
        end,
        AddMediaItemToTrack = function()
            created_items = created_items + 1
            return {}
        end,
        AddTakeToMediaItem = function()
            return {}
        end,
        SetMediaItemTake_Source = function()
            return true
        end,
        SetMediaItemInfo_Value = function()
            return true
        end,
        GetSetMediaItemInfo_String = function(_, parameter, value)
            assert_equal(parameter, "P_EXT:REAPER_SONG_SCHEDULER_KEY")
            tagged_key = value
            return true
        end,
        GetSetMediaItemTakeInfo_String = function()
            return true
        end,
        AddProjectMarker2 = function(_, _, _, _, name, _, color)
            marker_names[#marker_names + 1] = name
            marker_colors[#marker_colors + 1] = color
            return 40 + #marker_names
        end,
    }
    local schedule = {
        {
            key = "A",
            path = "a.wav",
            name = "Song A",
            duration = 300,
            position = 0,
            slots = 1,
            marker_name = "S01",
            color_name = "red",
            status = "MATCHED",
            is_group_start = true,
            group_marker_name = "Artist A",
        },
        {
            key = "B",
            path = "",
            name = "Song B",
            duration = nil,
            position = 600,
            slots = 1,
            marker_name = "S02",
            color_name = "green",
            status = "MISSING",
            is_group_start = false,
        },
    }

    local result, error_message = new_adapter(api):apply_manifest_schedule(
        0,
        {},
        schedule,
        1,
        600
    )
    assert_equal(error_message, nil)
    assert_equal(result.inserted, 2)
    assert_equal(created_items, 1)
    assert_equal(tagged_key, "A")
    assert_equal(marker_names[1], "Artist A")
    assert_equal(marker_colors[1], 505)
    assert_equal(marker_names[2], "S01")
    assert_equal(marker_names[3], "S02 [MISSING]")
    assert_equal(schedule[1].group_marker_id, 41)
    assert_equal(schedule[1].marker_id, 42)
    assert_equal(schedule[2].marker_id, 43)
end

local function test_manifest_cleanup_deletes_group_and_song_markers()
    local deleted_marker_ids = {}
    local api = {
        CountTrackMediaItems = function()
            return 0
        end,
        DeleteProjectMarker = function(_, marker_id)
            deleted_marker_ids[marker_id] = true
            return true
        end,
    }
    local existing_state = {
        schema_version = 2,
        entries = {
            { marker_id = 10, group_marker_id = 20 },
            { marker_id = 11, group_marker_id = nil },
        },
    }

    local result, error_message =
        new_adapter(api):clear_manifest_content(0, {}, existing_state)
    assert_equal(error_message, nil)
    assert_equal(result.deleted_markers, 3)
    assert_equal(deleted_marker_ids[10], true)
    assert_equal(deleted_marker_ids[11], true)
    assert_equal(deleted_marker_ids[20], true)
end

local function test_converter_command_quotes_windows_paths()
    local command = Helpers.build_converter_command(
        "C:\\Windows\\powershell.exe",
        "C:\\Scripts\\excel manifest.ps1",
        {
            WorkbookPath = "C:\\Show Files\\songs.xlsx",
            WorktrackRoot = "C:\\Show Files\\Audio",
            ManifestPath = "C:\\Show Files\\manifest.tsv",
            OverridesPath = "C:\\Scripts\\overrides.tsv",
            DiagnosticsPath = "C:\\Show Files\\diagnostics.txt",
        }
    )

    assert_contains(command, '"C:\\Windows\\powershell.exe"')
    assert_contains(command, '-File "C:\\Scripts\\excel manifest.ps1"')
    assert_contains(command, '-WorkbookPath "C:\\Show Files\\songs.xlsx"')
end

local function test_exec_process_result_parses_exit_code()
    local exit_code, output = Helpers.parse_exec_process_result("0\nConverted 12 rows.\n")
    assert_equal(exit_code, 0)
    assert_contains(output, "Converted 12 rows.")

    local missing_code, error_message = Helpers.parse_exec_process_result(nil)
    assert_equal(missing_code, nil)
    assert_contains(error_message, "start")
end

local tests = {
    test_apply_queue_waits_for_one_render_frame = test_apply_queue_waits_for_one_render_frame,
    test_duplicate_song_tracks_are_rejected = test_duplicate_song_tracks_are_rejected,
    test_entry_script_compiles = test_entry_script_compiles,
    test_file_dialog_errors_are_returned_instead_of_raised = test_file_dialog_errors_are_returned_instead_of_raised,
    test_legacy_file_dialog_is_used_when_modern_api_is_unavailable = test_legacy_file_dialog_is_used_when_modern_api_is_unavailable,
    test_manifest_parser_preserves_empty_fields = test_manifest_parser_preserves_empty_fields,
    test_manifest_parser_rejects_duplicate_keys = test_manifest_parser_rejects_duplicate_keys,
    test_manifest_parser_rejects_malformed_rows = test_manifest_parser_rejects_malformed_rows,
    test_manifest_schedule_rejects_matched_entry_without_duration = test_manifest_schedule_rejects_matched_entry_without_duration,
    test_manifest_schedule_marks_only_first_row_of_performance = test_manifest_schedule_marks_only_first_row_of_performance,
    test_manifest_schedule_uses_day_palettes_and_resets_markers = test_manifest_schedule_uses_day_palettes_and_resets_markers,
    test_manifest_probe_marks_unreadable_media = test_manifest_probe_marks_unreadable_media,
    test_append_requires_an_exact_existing_prefix = test_append_requires_an_exact_existing_prefix,
    test_scheduler_state_round_trip = test_scheduler_state_round_trip,
    test_scheduler_state_reads_schema_one = test_scheduler_state_reads_schema_one,
    test_manifest_apply_creates_status_markers_without_media_items = test_manifest_apply_creates_status_markers_without_media_items,
    test_manifest_cleanup_deletes_group_and_song_markers = test_manifest_cleanup_deletes_group_and_song_markers,
    test_converter_command_quotes_windows_paths = test_converter_command_quotes_windows_paths,
    test_exec_process_result_parses_exit_code = test_exec_process_result_parses_exit_code,
    test_semantic_green_marker_is_accepted = test_semantic_green_marker_is_accepted,
    test_transaction_preserves_prior_undo_when_nothing_changed = test_transaction_preserves_prior_undo_when_nothing_changed,
}

for name, test in pairs(tests) do
    local ok, error_message = pcall(test)
    if ok then
        print("PASS " .. name)
        passed = passed + 1
    else
        print("FAIL " .. name)
        print(error_message)
        failed = failed + 1
    end
end

print(string.format("%d passed, %d failed", passed, failed))
if failed > 0 then
    os.exit(1)
end
