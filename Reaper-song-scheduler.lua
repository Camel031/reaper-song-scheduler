local SCRIPT_NAME = "Reaper-song-scheduler"
local PROJECT = 0
local SLOT_SECONDS = 600

local source = debug.getinfo(1, "S").source
local script_path = source:sub(1, 1) == "@" and source:sub(2) or source
local script_directory = script_path:match("^(.*[/\\])") or ""

if not reaper.ImGui_GetBuiltinPath then
    reaper.MB(
        "ReaImGui is required. Install ReaImGui with ReaPack, then run this script again.",
        SCRIPT_NAME,
        0
    )
    return
end

package.path = reaper.ImGui_GetBuiltinPath() .. "/?.lua;" .. package.path
local ImGui = require("imgui")("0.10")
local Core = dofile(script_directory .. "song_scheduler_core.lua")
local Adapter = dofile(script_directory .. "song_scheduler_reaper.lua")
local Helpers = dofile(script_directory .. "song_scheduler_ui_helpers.lua")
local Manifest = dofile(script_directory .. "song_scheduler_manifest.lua")

local CUSTOM_COLOR_FLAG = 0x1000000
local colors = {
    red = reaper.ColorToNative(255, 40, 40) | CUSTOM_COLOR_FLAG,
    green = reaper.ColorToNative(0, 205, 90) | CUSTOM_COLOR_FLAG,
    blue = reaper.ColorToNative(40, 120, 255) | CUSTOM_COLOR_FLAG,
    yellow = reaper.ColorToNative(255, 205, 0) | CUSTOM_COLOR_FLAG,
    white = reaper.ColorToNative(255, 255, 255) | CUSTOM_COLOR_FLAG,
}
local adapter = Adapter.new(reaper, Core, colors)
local ctx = ImGui.CreateContext(SCRIPT_NAME)

local function dirname(path)
    return tostring(path or ""):match("^(.*)[/\\][^/\\]+$") or ""
end

local function join_path(left, right)
    if left == "" then
        return right
    end
    return left:gsub("[/\\]+$", "") .. "\\" .. right
end

local function find_file_recursive(root, predicate, depth)
    depth = depth or 0
    if depth > 4 then
        return nil
    end

    local file_index = 0
    while true do
        local name = reaper.EnumerateFiles(root, file_index)
        if not name then
            break
        end
        if predicate(name) then
            return join_path(root, name)
        end
        file_index = file_index + 1
    end

    local directory_index = 0
    while true do
        local name = reaper.EnumerateSubdirectories(root, directory_index)
        if not name then
            break
        end
        local found = find_file_recursive(
            join_path(root, name),
            predicate,
            depth + 1
        )
        if found then
            return found
        end
        directory_index = directory_index + 1
    end
    return nil
end

local function find_worktrack_root(project_directory)
    local directory_index = 0
    while true do
        local name = reaper.EnumerateSubdirectories(project_directory, directory_index)
        if not name then
            break
        end
        local candidate = join_path(project_directory, name)
        local child_index = 0
        local has_day_one = false
        local has_day_two = false
        while true do
            local child = reaper.EnumerateSubdirectories(candidate, child_index)
            if not child then
                break
            end
            local upper = child:upper()
            has_day_one = has_day_one or upper:find("DAY ONE", 1, true) ~= nil
            has_day_two = has_day_two or upper:find("DAY TWO", 1, true) ~= nil
            child_index = child_index + 1
        end
        if has_day_one and has_day_two then
            return candidate
        end
        directory_index = directory_index + 1
    end
    return ""
end

local _, project_file = reaper.EnumProjects(-1)
local project_directory = dirname(project_file)
local default_workbook = project_directory ~= "" and find_file_recursive(
    project_directory,
    function(name)
        local lower = name:lower()
        return lower:match("%.xlsx$") and lower:sub(1, 2) ~= "~$"
    end
) or nil
local data_directory = join_path(project_directory, ".reaper-song-scheduler")
local paths = {
    WorkbookPath = default_workbook or "",
    WorktrackRoot = project_directory ~= "" and find_worktrack_root(project_directory) or "",
    ManifestPath = join_path(data_directory, "manifest.tsv"),
    OverridesPath = join_path(script_directory, "worktrack_overrides.tsv"),
    DiagnosticsPath = join_path(data_directory, "diagnostics.txt"),
}

local state = {
    preview = nil,
    append_index = nil,
    append_error = nil,
    applying = false,
    loading = true,
    pending_apply = nil,
    pending_refresh = { wait_frames = 1 },
    error_message = nil,
    success_message = nil,
    open = true,
}

local function log_error(message)
    reaper.ShowConsoleMsg(string.format("[%s] %s\n", SCRIPT_NAME, tostring(message)))
end

local function set_error(message)
    state.error_message = tostring(message)
    state.success_message = nil
    state.loading = false
    log_error(message)
end

local function clear_feedback()
    state.error_message = nil
    state.success_message = nil
end

local function invalidate_preview()
    state.preview = nil
    state.append_index = nil
    state.append_error = nil
    clear_feedback()
end

local function queue_refresh()
    if state.loading or state.applying then
        return
    end
    state.loading = true
    state.pending_refresh = { wait_frames = 1 }
    clear_feedback()
end

local function take_pending_refresh()
    local pending = state.pending_refresh
    if not pending then
        return false
    end
    if pending.wait_frames > 0 then
        pending.wait_frames = pending.wait_frames - 1
        return false
    end
    state.pending_refresh = nil
    return true
end

local function read_text_file(path)
    local file, open_error = io.open(path, "rb")
    if not file then
        return nil, tostring(open_error)
    end
    local text = file:read("*a")
    local closed, close_error = file:close()
    if not closed then
        return nil, tostring(close_error)
    end
    return text, nil
end

local function refresh_preview()
    state.preview = nil
    state.append_index = nil
    state.append_error = nil

    if project_directory == "" then
        set_error("Save the active REAPER project before refreshing.")
        return
    end
    if paths.WorkbookPath == "" then
        set_error("Workbook path is required.")
        return
    end
    if paths.WorktrackRoot == "" then
        set_error("Worktrack root is required.")
        return
    end

    local command = Helpers.build_converter_command(
        "powershell.exe",
        join_path(script_directory, "excel_manifest.ps1"),
        paths
    )
    local raw_result = reaper.ExecProcess(command, 120000)
    local exit_code, process_output = Helpers.parse_exec_process_result(raw_result)
    if not exit_code then
        set_error(process_output)
        return
    end
    if exit_code ~= 0 then
        local diagnostics = read_text_file(paths.DiagnosticsPath)
        set_error(
            "Manifest conversion failed. "
                .. (diagnostics or process_output or "See the REAPER console.")
        )
        return
    end

    local entries, manifest_error = Manifest.load(paths.ManifestPath)
    if not entries then
        set_error(manifest_error)
        return
    end
    if #entries == 0 then
        set_error("The workbook contains no schedule rows.")
        return
    end

    local probed, probe_error = adapter:probe_manifest_entries(entries)
    if not probed then
        set_error(probe_error)
        return
    end
    local schedule, schedule_error = Core.build_manifest_schedule(probed, {
        slot_seconds = SLOT_SECONDS,
        start_time = 0,
    })
    if not schedule then
        set_error(schedule_error)
        return
    end

    local track, track_error = adapter:find_song_track(PROJECT)
    if not track then
        set_error(track_error)
        return
    end

    local existing_state, metadata_error = adapter:read_scheduler_state(PROJECT)
    if metadata_error then
        state.append_error = metadata_error
    else
        state.append_index, state.append_error = adapter:validate_append(
            existing_state,
            schedule
        )
        if state.append_index and state.append_index > #schedule then
            state.append_error = "There are no new Excel rows to append."
            state.append_index = nil
        end
    end

    local counts = {}
    for _, entry in ipairs(schedule) do
        counts[entry.status] = (counts[entry.status] or 0) + 1
    end
    state.preview = {
        track = track,
        schedule = schedule,
        counts = counts,
        workbook_path = paths.WorkbookPath,
        worktrack_root = paths.WorktrackRoot,
    }
    state.loading = false
    state.error_message = nil
end

local function queue_apply(mode)
    if not state.preview then
        set_error("Refresh the preview before applying.")
        return
    end
    if state.preview.workbook_path ~= paths.WorkbookPath
        or state.preview.worktrack_root ~= paths.WorktrackRoot
    then
        set_error("Paths changed after Refresh. Refresh again before applying.")
        return
    end
    if Helpers.queue_apply(state, state.preview, mode) then
        clear_feedback()
    end
end

local function perform_pending_apply(pending)
    local result, apply_error, error_details = adapter:apply_manifest_transaction(
        PROJECT,
        pending.preview.track,
        pending.preview.schedule,
        pending.mode,
        pending.preview.workbook_path,
        SLOT_SECONDS
    )

    if result then
        state.success_message = string.format(
            "Inserted %d schedule rows from %s through %s. Next slot: %s. Project was not saved.",
            result.inserted,
            result.first_marker,
            result.last_marker,
            Helpers.format_time(result.next_time)
        )
        state.error_message = nil
        state.append_index = nil
        state.append_error = "Refresh before running another Append."
    else
        if error_details then
            log_error(error_details)
        end
        set_error(apply_error)
    end
    state.applying = false
end

local function choose_workbook()
    local selected, dialog_error = Helpers.choose_audio_paths(
        reaper,
        "Select schedule workbook",
        paths.WorkbookPath,
        "Excel workbooks|*.xlsx"
    )
    if not selected then
        set_error(dialog_error)
        return
    end
    if #selected > 0 then
        paths.WorkbookPath = selected[1]
        invalidate_preview()
    end
end

local function draw_paths()
    ImGui.SeparatorText(ctx, "Sources")
    ImGui.BeginDisabled(ctx, state.loading or state.applying)

    ImGui.SetNextItemWidth(ctx, -115)
    local workbook_changed
    workbook_changed, paths.WorkbookPath = ImGui.InputText(
        ctx,
        "Workbook",
        paths.WorkbookPath
    )
    if workbook_changed then
        invalidate_preview()
    end
    ImGui.SameLine(ctx)
    if ImGui.Button(ctx, "Choose...", 100, 0) then
        choose_workbook()
    end

    ImGui.SetNextItemWidth(ctx, -1)
    local root_changed
    root_changed, paths.WorktrackRoot = ImGui.InputText(
        ctx,
        "Worktrack root",
        paths.WorktrackRoot
    )
    if root_changed then
        invalidate_preview()
    end

    if ImGui.Button(ctx, "Refresh Excel and audio", 190, 0) then
        queue_refresh()
    end
    ImGui.EndDisabled(ctx)
end

local function count_status(counts, name)
    return counts[name] or 0
end

local function draw_preview()
    ImGui.SeparatorText(ctx, "Preview")
    if state.loading and not state.preview then
        ImGui.TextWrapped(ctx, "Loading workbook and scanning audio files...")
        return
    end
    if not state.preview then
        ImGui.TextWrapped(ctx, "No preview. Check the paths, then run Refresh.")
        return
    end

    local schedule = state.preview.schedule
    local counts = state.preview.counts
    local last = schedule[#schedule]
    local end_time = last.position + last.slots * SLOT_SECONDS
    ImGui.TextWrapped(ctx, string.format(
        "%d rows | matched %d | combined %d | warnings %d | missing %d | ambiguous %d | unreadable %d | end %s",
        #schedule,
        count_status(counts, "MATCHED"),
        count_status(counts, "COMBINED"),
        count_status(counts, "WARNING"),
        count_status(counts, "MISSING"),
        count_status(counts, "AMBIGUOUS"),
        count_status(counts, "UNREADABLE"),
        Helpers.format_time(end_time)
    ))

    if ImGui.BeginChild(ctx, "##schedule_preview", -1, 390, ImGui.ChildFlags_Borders) then
        for _, entry in ipairs(schedule) do
            local duration = entry.duration and Helpers.format_time(entry.duration) or "--:--:--"
            local path_name = entry.path ~= "" and Helpers.basename(entry.path) or "(no media)"
            if entry.is_group_start then
                ImGui.TextWrapped(ctx, string.format(
                    "GROUP  %s  %s  white",
                    entry.group_marker_name,
                    Helpers.format_time(entry.position)
                ))
            end
            ImGui.TextWrapped(ctx, string.format(
                "%s  %s  %s  %s  %s",
                entry.day,
                entry.performance,
                entry.marker_name,
                Helpers.format_time(entry.position),
                entry.color_name
            ))
            ImGui.TextWrapped(ctx, string.format(
                "    %s | %s | %s | %d slot(s) | %s",
                entry.artist or "",
                entry.song or "",
                duration,
                entry.slots,
                entry.status
            ))
            ImGui.TextDisabled(ctx, "    " .. path_name)
            if entry.detail and entry.detail ~= "" then
                ImGui.TextDisabled(ctx, "    " .. entry.detail)
            end
        end
        ImGui.EndChild(ctx)
    end
end

local function draw_actions()
    ImGui.SeparatorText(ctx, "Apply")
    ImGui.TextWrapped(
        ctx,
        "Rebuild clears SONG items and scheduler markers, then starts at 00:00:00. Append only adds an unchanged Excel suffix."
    )

    local disabled = state.loading or state.applying or not state.preview
    ImGui.BeginDisabled(ctx, disabled)
    if ImGui.Button(ctx, "Rebuild all", 150, 0) then
        ImGui.OpenPopup(ctx, "Confirm rebuild")
    end
    ImGui.EndDisabled(ctx)

    ImGui.SameLine(ctx)
    ImGui.BeginDisabled(ctx, disabled or state.append_index == nil)
    if ImGui.Button(ctx, "Append new rows", 170, 0) then
        queue_apply("append")
    end
    ImGui.EndDisabled(ctx)

    if state.append_error then
        ImGui.TextDisabled(ctx, "Append unavailable: " .. state.append_error)
    end

    local center_x, center_y = ImGui.Viewport_GetCenter(ImGui.GetWindowViewport(ctx))
    ImGui.SetNextWindowPos(ctx, center_x, center_y, ImGui.Cond_Appearing, 0.5, 0.5)
    if ImGui.BeginPopupModal(
        ctx,
        "Confirm rebuild",
        nil,
        ImGui.WindowFlags_AlwaysAutoResize
    ) then
        ImGui.TextWrapped(
            ctx,
            "This deletes all media items on SONG and the scheduler markers, then applies the full preview."
        )
        ImGui.TextWrapped(ctx, "The batch is one Undo step and the project is not saved.")
        if ImGui.Button(ctx, "Rebuild", 120, 0) then
            ImGui.CloseCurrentPopup(ctx)
            queue_apply("rebuild")
        end
        ImGui.SameLine(ctx)
        if ImGui.Button(ctx, "Cancel", 120, 0) then
            ImGui.CloseCurrentPopup(ctx)
        end
        ImGui.EndPopup(ctx)
    end
end

local function draw_feedback()
    if state.error_message then
        ImGui.Separator(ctx)
        ImGui.TextWrapped(ctx, "Error: " .. state.error_message)
    elseif state.success_message then
        ImGui.Separator(ctx)
        ImGui.TextWrapped(ctx, "Success: " .. state.success_message)
    elseif state.applying then
        ImGui.Separator(ctx)
        ImGui.TextWrapped(ctx, "Applying schedule...")
    end
    ImGui.TextDisabled(ctx, "Changes affect only the active project. Save manually after checking the result.")
end

local function draw_window()
    ImGui.SetNextWindowSize(ctx, 980, 850, ImGui.Cond_FirstUseEver)
    local visible
    visible, state.open = ImGui.Begin(ctx, SCRIPT_NAME, state.open)
    if visible then
        ImGui.TextWrapped(
            ctx,
            "Excel order controls the SONG track schedule. Audio duration uses 10-minute slots; unresolved rows reserve one slot."
        )
        draw_paths()
        draw_preview()
        draw_actions()
        draw_feedback()
    end
    ImGui.End(ctx)
end

local function run_frame()
    if take_pending_refresh() then
        refresh_preview()
        return
    end

    local pending = Helpers.take_pending_apply(state)
    if pending then
        perform_pending_apply(pending)
        return
    end
    draw_window()
end

local function loop()
    local ok, error_message = xpcall(run_frame, debug.traceback)
    if not ok then
        log_error(error_message)
        reaper.MB(
            "The scheduler stopped because of an unexpected error. See the REAPER console for details.",
            SCRIPT_NAME,
            0
        )
        return
    end

    if state.open then
        reaper.defer(loop)
    end
end

reaper.defer(loop)
