local Adapter = {}
Adapter.__index = Adapter

local POSITION_TOLERANCE = 0.001
local SUCCESS_UNDO_DESCRIPTION = "Schedule songs on SONG track"
local FAILURE_UNDO_DESCRIPTION = "Failed song scheduling"
local EXT_STATE_SECTION = "REAPER_SONG_SCHEDULER"
local EXT_STATE_KEY = "state"
local SCHEMA_VERSION = 2
local LEGACY_SCHEMA_VERSION = 1

local function file_name(path)
    return path:match("([^/\\]+)$") or path
end

local function take_name(name)
    return (name:gsub("%.[^%.]+$", ""))
end

local function copy_table(value)
    local result = {}
    for key, item in pairs(value) do
        result[key] = item
    end
    return result
end

local function split_preserving_empty(value, separator)
    local values = {}
    local cursor = 1
    while true do
        local position = string.find(value, separator, cursor, true)
        if not position then
            values[#values + 1] = string.sub(value, cursor)
            break
        end
        values[#values + 1] = string.sub(value, cursor, position - 1)
        cursor = position + #separator
    end
    return values
end

local function encode_field(value)
    local encoded = tostring(value or "")
    encoded = encoded:gsub("%%", "%%25")
    encoded = encoded:gsub("\t", "%%09")
    encoded = encoded:gsub("\r", "%%0D")
    encoded = encoded:gsub("\n", "%%0A")
    return encoded
end

local function decode_field(value)
    local decoded = value:gsub("%%0A", "\n")
    decoded = decoded:gsub("%%0D", "\r")
    decoded = decoded:gsub("%%09", "\t")
    decoded = decoded:gsub("%%25", "%%")
    return decoded
end

local function has_media(status)
    return status == "MATCHED" or status == "COMBINED" or status == "WARNING"
end

function Adapter.new(api, core, colors)
    assert(type(api) == "table", "REAPER API table is required.")
    assert(type(core) == "table", "Scheduler core is required.")
    assert(
        type(colors) == "table"
            and colors.red
            and colors.green
            and colors.blue
            and colors.yellow
            and colors.white,
        "Red, green, blue, yellow, and white colors are required."
    )

    return setmetatable({
        api = api,
        core = core,
        colors = colors,
    }, Adapter)
end

function Adapter:find_song_track(project)
    local matching_track = nil
    local match_count = 0
    local track_count = self.api.CountTracks(project)
    for index = 0, track_count - 1 do
        local track = self.api.GetTrack(project, index)
        local ok, name = self.api.GetTrackName(track)
        if ok and name == "SONG" then
            matching_track = track
            match_count = match_count + 1
        end
    end

    if match_count == 0 then
        return nil, "The active project does not contain a track named SONG."
    end
    if match_count > 1 then
        return nil, "The active project contains more than one track named SONG. Keep exactly one before applying."
    end
    return matching_track, nil
end

function Adapter:probe_audio(path)
    if type(path) ~= "string" or path == "" then
        return nil, "Audio file path is required."
    end

    local source = self.api.PCM_Source_CreateFromFile(path)
    if not source then
        return nil, string.format("REAPER could not open audio file: %s", path)
    end

    local ok, length, length_is_quarter_notes = pcall(self.api.GetMediaSourceLength, source)
    self.api.PCM_Source_Destroy(source)
    if not ok then
        return nil, string.format("REAPER could not read audio duration: %s", path)
    end
    if length_is_quarter_notes then
        return nil, string.format("Beat-based media is not supported: %s", path)
    end
    if type(length) ~= "number" or length <= 0 then
        return nil, string.format("Audio duration must be greater than zero: %s", path)
    end

    return {
        path = path,
        name = file_name(path),
        duration = length,
    }, nil
end

function Adapter:probe_manifest_entries(entries)
    if type(entries) ~= "table" then
        return nil, "Manifest entries are required."
    end

    local result = {}
    for _, entry in ipairs(entries) do
        local probed = copy_table(entry)
        if has_media(probed.status) then
            local song, probe_error = self:probe_audio(probed.path)
            if song then
                probed.duration = song.duration
            else
                probed.status = "UNREADABLE"
                probed.duration = nil
                probed.detail = probed.detail ~= "" and probed.detail .. " | " .. probe_error
                    or probe_error
            end
        end
        result[#result + 1] = probed
    end

    return result, nil
end

function Adapter:write_scheduler_state(project, schedule, source_path)
    if type(schedule) ~= "table" then
        return nil, "Schedule is required for project metadata."
    end

    local lines = {
        "schema\t" .. tostring(SCHEMA_VERSION),
        "source\t" .. encode_field(source_path),
    }
    for _, entry in ipairs(schedule) do
        lines[#lines + 1] = table.concat({
            "entry",
            encode_field(entry.key),
            encode_field(entry.position),
            encode_field(entry.slots),
            encode_field(entry.marker_name),
            encode_field(entry.status),
            encode_field(entry.marker_id),
            encode_field(entry.group_marker_id),
        }, "\t")
    end

    local value = table.concat(lines, "\n")
    local written = self.api.SetProjExtState(
        project,
        EXT_STATE_SECTION,
        EXT_STATE_KEY,
        value
    )
    if type(written) ~= "number" or written <= 0 then
        return nil, "REAPER could not write scheduler project metadata."
    end
    return true, nil
end

function Adapter:read_scheduler_state(project)
    local found, value = self.api.GetProjExtState(
        project,
        EXT_STATE_SECTION,
        EXT_STATE_KEY
    )
    if not found or found == 0 or value == "" then
        return nil, nil
    end

    local state = {
        schema_version = nil,
        source_path = "",
        entries = {},
    }
    local lines = split_preserving_empty(value, "\n")
    for line_number, line in ipairs(lines) do
        line = line:gsub("\r$", "")
        local columns = split_preserving_empty(line, "\t")
        if columns[1] == "schema" and #columns == 2 then
            state.schema_version = tonumber(columns[2])
        elseif columns[1] == "source" and #columns == 2 then
            state.source_path = decode_field(columns[2])
        elseif columns[1] == "entry" and (#columns == 7 or #columns == 8) then
            local position = tonumber(decode_field(columns[3]))
            local slots = tonumber(decode_field(columns[4]))
            local marker_id = tonumber(decode_field(columns[7]))
            local group_marker_id = nil
            if #columns == 8 and columns[8] ~= "" then
                group_marker_id = tonumber(decode_field(columns[8]))
            end
            if not position
                or not slots
                or not marker_id
                or (#columns == 8 and columns[8] ~= "" and not group_marker_id)
            then
                return nil, string.format(
                    "Scheduler project metadata row %d contains invalid numbers.",
                    line_number
                )
            end
            state.entries[#state.entries + 1] = {
                key = decode_field(columns[2]),
                position = position,
                slots = slots,
                marker = decode_field(columns[5]),
                status = decode_field(columns[6]),
                marker_id = marker_id,
                group_marker_id = group_marker_id,
            }
        else
            return nil, string.format(
                "Scheduler project metadata row %d is invalid.",
                line_number
            )
        end
    end

    if state.schema_version ~= SCHEMA_VERSION
        and state.schema_version ~= LEGACY_SCHEMA_VERSION
    then
        return nil, string.format(
            "Scheduler project metadata schema %s is not supported.",
            tostring(state.schema_version)
        )
    end
    return state, nil
end

function Adapter:validate_append(existing_state, schedule)
    if not existing_state then
        return nil, "Scheduler project metadata is missing. Use Rebuild all first."
    end
    if existing_state.schema_version ~= SCHEMA_VERSION then
        if existing_state.schema_version == LEGACY_SCHEMA_VERSION then
            return nil, "Scheduler project metadata has no group markers. Use Rebuild all."
        end
        return nil, "Scheduler project metadata is incompatible. Use Rebuild all."
    end
    if type(schedule) ~= "table" then
        return nil, "Schedule is required."
    end
    if #existing_state.entries > #schedule then
        return nil, "The current Excel list is shorter than the project metadata. Use Rebuild all."
    end

    for index, previous in ipairs(existing_state.entries) do
        local current = schedule[index]
        local same = current
            and previous.key == current.key
            and previous.marker == current.marker_name
            and previous.status == current.status
            and previous.slots == current.slots
            and math.abs(previous.position - current.position) <= POSITION_TOLERANCE
        if same and current.is_group_start and not previous.group_marker_id then
            return nil, "Scheduler project metadata has no group markers. Use Rebuild all."
        end
        if not same then
            return nil, string.format(
                "Existing row %d no longer matches the Excel prefix. Use Rebuild all.",
                index
            )
        end
    end

    return #existing_state.entries + 1, nil
end


function Adapter:_highest_song_marker(project)
    local highest = nil
    local index = 0

    while true do
        local retval, is_region, position, _, name, marker_id, color =
            self.api.EnumProjectMarkers3(project, index)
        if retval == 0 then
            break
        end

        if not is_region then
            local song_number = name:match("^S(%d+)$")
            song_number = tonumber(song_number)
            if song_number and (not highest or song_number > highest.number) then
                highest = {
                    number = song_number,
                    name = name,
                    position = position,
                    marker_id = marker_id,
                    color = color,
                }
            end
        end
        index = index + 1
    end

    return highest
end

function Adapter:_marker_color_name(color)
    if color == self.colors.red then
        return "red"
    end
    if color == self.colors.green then
        return "green"
    end

    local red, green, blue = self.api.ColorFromNative(color & 0xFFFFFF)
    if red >= 96 and red >= green + 40 and red >= blue + 40 then
        return "red"
    end
    if green >= 96 and green >= red + 40 and green >= blue + 40 then
        return "green"
    end
    return nil
end

function Adapter:read_append_state(project, track, slot_seconds)
    slot_seconds = slot_seconds or 600
    local marker = self:_highest_song_marker(project)
    if not marker then
        return {
            start_time = 0,
            start_number = 1,
            start_color = "red",
        }, nil
    end

    local color_name = self:_marker_color_name(marker.color)
    if not color_name then
        return nil, string.format(
            "Marker %s does not use the scheduler red or green color.",
            marker.name
        )
    end

    local matching_item = nil
    local item_count = self.api.CountTrackMediaItems(track)
    for index = 0, item_count - 1 do
        local item = self.api.GetTrackMediaItem(track, index)
        local position = self.api.GetMediaItemInfo_Value(item, "D_POSITION")
        if math.abs(position - marker.position) <= POSITION_TOLERANCE then
            matching_item = item
            break
        end
    end

    if not matching_item then
        return nil, string.format(
            "Marker %s has no matching media item on the SONG track.",
            marker.name
        )
    end

    local item_length = self.api.GetMediaItemInfo_Value(matching_item, "D_LENGTH")
    local slots, slot_error = self.core.slot_count(item_length, slot_seconds)
    if not slots then
        return nil, string.format("Marker %s: %s", marker.name, slot_error)
    end

    local start_color, color_error = self.core.opposite_color(color_name)
    if not start_color then
        return nil, color_error
    end

    return {
        start_time = marker.position + slots * slot_seconds,
        start_number = marker.number + 1,
        start_color = start_color,
        last_marker = marker,
    }, nil
end

function Adapter:clear_rebuild_content(project, track)
    local deleted_items = 0
    for index = self.api.CountTrackMediaItems(track) - 1, 0, -1 do
        local item = self.api.GetTrackMediaItem(track, index)
        if not self.api.DeleteTrackMediaItem(track, item) then
            return nil, "REAPER could not delete an existing SONG media item."
        end
        deleted_items = deleted_items + 1
    end

    local marker_ids = {}
    local marker_index = 0
    while true do
        local retval, is_region, _, _, name, marker_id =
            self.api.EnumProjectMarkers3(project, marker_index)
        if retval == 0 then
            break
        end
        if not is_region and name:match("^S%d+$") then
            marker_ids[#marker_ids + 1] = marker_id
        end
        marker_index = marker_index + 1
    end

    local deleted_markers = 0
    for _, marker_id in ipairs(marker_ids) do
        if not self.api.DeleteProjectMarker(project, marker_id, false) then
            return nil, string.format("REAPER could not delete marker ID %d.", marker_id)
        end
        deleted_markers = deleted_markers + 1
    end

    return {
        deleted_items = deleted_items,
        deleted_markers = deleted_markers,
    }, nil
end

function Adapter:_create_item(track, entry)
    local source = self.api.PCM_Source_CreateFromFile(entry.path)
    if not source then
        return nil, string.format("REAPER could not open audio file: %s", entry.path)
    end

    local item = self.api.AddMediaItemToTrack(track)
    if not item then
        self.api.PCM_Source_Destroy(source)
        return nil, "REAPER could not create a media item on the SONG track."
    end

    local take = self.api.AddTakeToMediaItem(item)
    if not take then
        self.api.PCM_Source_Destroy(source)
        return nil, "REAPER could not create a take for a SONG media item."
    end

    if not self.api.SetMediaItemTake_Source(take, source) then
        self.api.PCM_Source_Destroy(source)
        return nil, string.format("REAPER could not attach audio source: %s", entry.path)
    end

    local item_values = {
        { "D_POSITION", entry.position },
        { "D_LENGTH", entry.duration },
        { "B_LOOPSRC", 0 },
    }
    for _, setting in ipairs(item_values) do
        if not self.api.SetMediaItemInfo_Value(item, setting[1], setting[2]) then
            return nil, string.format("REAPER could not set %s for %s.", setting[1], entry.name)
        end
    end

    local item_tag_ok = self.api.GetSetMediaItemInfo_String(
        item,
        "P_EXT:REAPER_SONG_SCHEDULER_KEY",
        entry.key or "",
        true
    )
    if not item_tag_ok then
        return nil, string.format("REAPER could not tag media item: %s", entry.name)
    end

    local take_name_ok = self.api.GetSetMediaItemTakeInfo_String(
        take,
        "P_NAME",
        take_name(entry.name),
        true
    )
    if not take_name_ok then
        return nil, string.format("REAPER could not name media take: %s", entry.name)
    end

    return item, nil
end

function Adapter:apply_schedule(project, track, schedule, slot_seconds)
    slot_seconds = slot_seconds or 600
    if type(schedule) ~= "table" or #schedule == 0 then
        return nil, "Schedule is empty."
    end

    for _, entry in ipairs(schedule) do
        local item, item_error = self:_create_item(track, entry)
        if not item then
            return nil, item_error
        end

        local marker_color = self.colors[entry.color_name]
        if not marker_color then
            return nil, string.format("Unknown marker color: %s", tostring(entry.color_name))
        end
        local marker_id = self.api.AddProjectMarker2(
            project,
            false,
            entry.position,
            0,
            entry.marker_name,
            -1,
            marker_color
        )
        if not marker_id or marker_id < 0 then
            return nil, string.format("REAPER could not create marker %s.", entry.marker_name)
        end
    end

    local first = schedule[1]
    local last = schedule[#schedule]
    return {
        inserted = #schedule,
        first_marker = first.marker_name,
        last_marker = last.marker_name,
        next_time = last.position + last.slots * slot_seconds,
    }, nil
end

local function marker_display_name(entry)
    if entry.status == "MISSING"
        or entry.status == "AMBIGUOUS"
        or entry.status == "UNREADABLE"
    then
        return string.format("%s [%s]", entry.marker_name, entry.status)
    end
    return entry.marker_name
end

function Adapter:apply_manifest_schedule(project, track, schedule, start_index, slot_seconds)
    slot_seconds = slot_seconds or 600
    start_index = start_index or 1
    if type(schedule) ~= "table" or #schedule == 0 then
        return nil, "Schedule is empty."
    end
    if start_index < 1 or start_index > #schedule then
        return nil, "Manifest start index is outside the schedule."
    end

    local inserted = 0
    for index = start_index, #schedule do
        local entry = schedule[index]
        if has_media(entry.status) then
            local item, item_error = self:_create_item(track, entry)
            if not item then
                return nil, item_error
            end
        end

        if entry.is_group_start then
            local group_marker_id = self.api.AddProjectMarker2(
                project,
                false,
                entry.position,
                0,
                entry.group_marker_name,
                -1,
                self.colors.white
            )
            if not group_marker_id or group_marker_id < 0 then
                return nil, string.format(
                    "REAPER could not create group marker %s.",
                    entry.group_marker_name
                )
            end
            entry.group_marker_id = group_marker_id
        end

        local marker_color = self.colors[entry.color_name]
        if not marker_color then
            return nil, string.format("Unknown marker color: %s", tostring(entry.color_name))
        end
        local marker_id = self.api.AddProjectMarker2(
            project,
            false,
            entry.position,
            0,
            marker_display_name(entry),
            -1,
            marker_color
        )
        if not marker_id or marker_id < 0 then
            return nil, string.format("REAPER could not create marker %s.", entry.marker_name)
        end
        entry.marker_id = marker_id
        inserted = inserted + 1
    end

    local first = schedule[start_index]
    local last = schedule[#schedule]
    return {
        inserted = inserted,
        first_marker = first.marker_name,
        last_marker = last.marker_name,
        next_time = last.position + last.slots * slot_seconds,
    }, nil
end

local function is_legacy_scheduler_marker(name)
    local base = tostring(name or ""):gsub("%s+%[[A-Z]+%]$", "")
    return base:match("^S%d+$") ~= nil
        or base:match("^S%d+%+S%d+$") ~= nil
end

function Adapter:clear_manifest_content(project, track, existing_state)
    local deleted_items = 0
    for index = self.api.CountTrackMediaItems(track) - 1, 0, -1 do
        local item = self.api.GetTrackMediaItem(track, index)
        if not self.api.DeleteTrackMediaItem(track, item) then
            return nil, "REAPER could not delete an existing SONG media item."
        end
        deleted_items = deleted_items + 1
    end

    local marker_ids = {}
    if existing_state then
        for _, entry in ipairs(existing_state.entries) do
            marker_ids[#marker_ids + 1] = entry.marker_id
            if entry.group_marker_id then
                marker_ids[#marker_ids + 1] = entry.group_marker_id
            end
        end
    else
        local marker_index = 0
        while true do
            local retval, is_region, _, _, name, marker_id =
                self.api.EnumProjectMarkers3(project, marker_index)
            if retval == 0 then
                break
            end
            if not is_region and is_legacy_scheduler_marker(name) then
                marker_ids[#marker_ids + 1] = marker_id
            end
            marker_index = marker_index + 1
        end
    end

    for _, marker_id in ipairs(marker_ids) do
        if not self.api.DeleteProjectMarker(project, marker_id, false) then
            return nil, string.format("REAPER could not delete marker ID %d.", marker_id)
        end
    end

    return {
        deleted_items = deleted_items,
        deleted_markers = #marker_ids,
    }, nil
end

function Adapter:apply_manifest_transaction(
    project,
    track,
    schedule,
    mode,
    source_path,
    slot_seconds
)
    local existing_state, state_error = self:read_scheduler_state(project)
    if state_error then
        return nil, state_error, nil
    end

    local start_index = 1
    if mode == "append" then
        local append_error
        start_index, append_error = self:validate_append(existing_state, schedule)
        if not start_index then
            return nil, append_error, nil
        end
        if start_index > #schedule then
            return nil, "There are no new Excel rows to append.", nil
        end
        for index, previous in ipairs(existing_state.entries) do
            schedule[index].marker_id = previous.marker_id
            schedule[index].group_marker_id = previous.group_marker_id
        end
    elseif mode ~= "rebuild" then
        return nil, "Operation must be rebuild or append.", nil
    end

    local previous_undo_description = self.api.Undo_CanUndo2(project)
    self.api.Undo_BeginBlock2(project)
    self.api.PreventUIRefresh(1)

    local ok, result_or_error = xpcall(function()
        if mode == "rebuild" then
            local cleared, clear_error = self:clear_manifest_content(
                project,
                track,
                existing_state
            )
            if not cleared then
                error(clear_error, 0)
            end
        end

        local result, apply_error = self:apply_manifest_schedule(
            project,
            track,
            schedule,
            start_index,
            slot_seconds
        )
        if not result then
            error(apply_error, 0)
        end

        local saved, save_error = self:write_scheduler_state(
            project,
            schedule,
            source_path
        )
        if not saved then
            error(save_error, 0)
        end
        return result
    end, function(message)
        return {
            message = tostring(message),
            details = debug.traceback(tostring(message), 2),
        }
    end)

    self.api.PreventUIRefresh(-1)

    if ok then
        self.api.Undo_EndBlock2(project, SUCCESS_UNDO_DESCRIPTION, -1)
        self.api.UpdateArrange()
        return result_or_error, nil, nil
    end

    self.api.Undo_EndBlock2(project, FAILURE_UNDO_DESCRIPTION, -1)
    local current_undo_description = self.api.Undo_CanUndo2(project)
    local rollback_note
    if current_undo_description == FAILURE_UNDO_DESCRIPTION then
        local undo_result = self.api.Undo_DoUndo2(project)
        rollback_note = undo_result ~= 0
            and "The partial batch was rolled back."
            or "Automatic rollback failed; use Undo immediately."
    elseif current_undo_description == previous_undo_description then
        rollback_note = "No partial changes were made."
    else
        rollback_note = "The failure did not create a recognizable Undo point; review the project before continuing."
    end

    self.api.UpdateArrange()
    return nil, string.format("%s %s", result_or_error.message, rollback_note), result_or_error.details
end

function Adapter:apply_transaction(project, track, schedule, mode, slot_seconds)
    local previous_undo_description = self.api.Undo_CanUndo2(project)
    self.api.Undo_BeginBlock2(project)
    self.api.PreventUIRefresh(1)

    local ok, result_or_error = xpcall(function()
        if mode == "rebuild" then
            local cleared, clear_error = self:clear_rebuild_content(project, track)
            if not cleared then
                error(clear_error, 0)
            end
        end

        local result, apply_error = self:apply_schedule(
            project,
            track,
            schedule,
            slot_seconds
        )
        if not result then
            error(apply_error, 0)
        end
        return result
    end, function(message)
        return {
            message = tostring(message),
            details = debug.traceback(tostring(message), 2),
        }
    end)

    self.api.PreventUIRefresh(-1)

    if ok then
        self.api.Undo_EndBlock2(project, SUCCESS_UNDO_DESCRIPTION, -1)
        self.api.UpdateArrange()
        return result_or_error, nil, nil
    end

    self.api.Undo_EndBlock2(project, FAILURE_UNDO_DESCRIPTION, -1)
    local current_undo_description = self.api.Undo_CanUndo2(project)
    local rollback_note
    if current_undo_description == FAILURE_UNDO_DESCRIPTION then
        local undo_result = self.api.Undo_DoUndo2(project)
        rollback_note = undo_result ~= 0
            and "The partial batch was rolled back."
            or "Automatic rollback failed; use Undo immediately."
    elseif current_undo_description == previous_undo_description then
        rollback_note = "No partial changes were made."
    else
        rollback_note = "The failure did not create a recognizable Undo point; review the project before continuing."
    end

    self.api.UpdateArrange()
    return nil, string.format("%s %s", result_or_error.message, rollback_note), result_or_error.details
end

return Adapter
