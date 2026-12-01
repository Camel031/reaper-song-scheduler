local Core = {}

local DEFAULT_SLOT_SECONDS = 600

local function trim(value)
    return value:match("^%s*(.-)%s*$")
end

local function is_positive_integer(value)
    return type(value) == "number" and value >= 1 and value % 1 == 0
end

function Core.parse_group_counts(text)
    if type(text) ~= "string" or trim(text) == "" then
        return nil, "Group counts are required."
    end

    local counts = {}
    local cursor = 1

    while true do
        local comma = string.find(text, ",", cursor, true)
        local token
        if comma then
            token = string.sub(text, cursor, comma - 1)
        else
            token = string.sub(text, cursor)
        end

        token = trim(token)
        local value = tonumber(token)
        if token == "" or not is_positive_integer(value) then
            return nil, "Group counts must contain positive integers separated by commas."
        end
        counts[#counts + 1] = value

        if not comma then
            break
        end
        cursor = comma + 1
    end

    return counts, nil
end

function Core.validate_group_counts(counts, song_count)
    if type(counts) ~= "table" or #counts == 0 then
        return false, "Group counts are required."
    end
    if not is_positive_integer(song_count) then
        return false, "Song count must be a positive integer."
    end

    local total = 0
    for _, value in ipairs(counts) do
        if not is_positive_integer(value) then
            return false, "Group counts must contain positive integers."
        end
        total = total + value
    end

    if total ~= song_count then
        return false, string.format(
            "Group counts total %d, but the song list contains %d files.",
            total,
            song_count
        )
    end

    return true, nil
end

function Core.slot_count(duration_seconds, slot_seconds)
    slot_seconds = slot_seconds or DEFAULT_SLOT_SECONDS
    if type(duration_seconds) ~= "number" or duration_seconds <= 0 then
        return nil, "Song duration must be greater than zero."
    end
    if type(slot_seconds) ~= "number" or slot_seconds <= 0 then
        return nil, "Slot duration must be greater than zero."
    end

    return math.max(1, math.ceil(duration_seconds / slot_seconds)), nil
end

function Core.marker_name(number)
    if not is_positive_integer(number) then
        return nil, "Marker number must be a positive integer."
    end
    return string.format("S%02d", number)
end

function Core.opposite_color(color_name)
    if color_name == "red" then
        return "green", nil
    end
    if color_name == "green" then
        return "red", nil
    end
    return nil, "Start color must be red or green."
end

function Core.build_schedule(songs, counts, options)
    if type(songs) ~= "table" or #songs == 0 then
        return nil, "At least one song is required."
    end

    local counts_valid, counts_error = Core.validate_group_counts(counts, #songs)
    if not counts_valid then
        return nil, counts_error
    end

    options = options or {}
    local start_time = options.start_time or 0
    local start_number = options.start_number or 1
    local start_color = options.start_color or "red"
    local slot_seconds = options.slot_seconds or DEFAULT_SLOT_SECONDS

    if type(start_time) ~= "number" or start_time < 0 then
        return nil, "Start time must be zero or greater."
    end
    if not is_positive_integer(start_number) then
        return nil, "Start marker number must be a positive integer."
    end
    local alternate_color, color_error = Core.opposite_color(start_color)
    if not alternate_color then
        return nil, color_error
    end

    local schedule = {}
    local position = start_time
    local marker_number = start_number
    local group_index = 1
    local remaining_in_group = counts[group_index]

    for _, song in ipairs(songs) do
        if type(song) ~= "table" or type(song.path) ~= "string" or song.path == "" then
            return nil, "Every song must have a file path."
        end

        local slots, slot_error = Core.slot_count(song.duration, slot_seconds)
        if not slots then
            return nil, string.format("%s: %s", song.name or song.path, slot_error)
        end

        local color_name = group_index % 2 == 1 and start_color or alternate_color
        schedule[#schedule + 1] = {
            path = song.path,
            name = song.name or song.path,
            duration = song.duration,
            position = position,
            slots = slots,
            marker_number = marker_number,
            marker_name = Core.marker_name(marker_number),
            group_index = group_index,
            color_name = color_name,
        }

        position = position + slots * slot_seconds
        marker_number = marker_number + 1
        remaining_in_group = remaining_in_group - 1
        if remaining_in_group == 0 then
            group_index = group_index + 1
            remaining_in_group = counts[group_index]
        end
    end

    return schedule, nil
end

function Core.build_manifest_schedule(entries, options)
    if type(entries) ~= "table" or #entries == 0 then
        return nil, "At least one manifest entry is required."
    end

    options = options or {}
    local slot_seconds = options.slot_seconds or DEFAULT_SLOT_SECONDS
    local position = options.start_time or 0
    if type(slot_seconds) ~= "number" or slot_seconds <= 0 then
        return nil, "Slot duration must be greater than zero."
    end
    if type(position) ~= "number" or position < 0 then
        return nil, "Start time must be zero or greater."
    end

    local palettes = {
        D1 = { "red", "green" },
        D2 = { "blue", "yellow" },
    }
    local schedule = {}
    local previous_day = nil
    local previous_performance = nil
    local group_index = 0

    for index, entry in ipairs(entries) do
        if type(entry) ~= "table" then
            return nil, string.format("Manifest entry %d is invalid.", index)
        end
        if not palettes[entry.day] then
            return nil, string.format(
                "Manifest entry %d has unsupported day '%s'.",
                index,
                tostring(entry.day)
            )
        end
        if type(entry.performance) ~= "string" or entry.performance == "" then
            return nil, string.format("Manifest entry %d has no performance.", index)
        end
        if type(entry.marker) ~= "string" or entry.marker == "" then
            return nil, string.format("Manifest entry %d has no marker.", index)
        end

        if entry.day ~= previous_day then
            group_index = 1
        elseif entry.performance ~= previous_performance then
            group_index = group_index + 1
        end

        local slots = 1
        local media_status = entry.status == "MATCHED"
            or entry.status == "COMBINED"
            or entry.status == "WARNING"
        if media_status then
            if type(entry.path) ~= "string" or entry.path == "" then
                return nil, string.format(
                    "Manifest entry %s is matched but has no file path.",
                    entry.key or tostring(index)
                )
            end
            local slot_error
            slots, slot_error = Core.slot_count(entry.duration, slot_seconds)
            if not slots then
                return nil, string.format(
                    "Manifest entry %s has invalid duration: %s",
                    entry.key or tostring(index),
                    slot_error
                )
            end
        end

        local is_group_start = entry.performance ~= previous_performance
        if is_group_start and (type(entry.artist) ~= "string" or entry.artist == "") then
            return nil, string.format("Manifest entry %d has no artist.", index)
        end

        local palette = palettes[entry.day]
        local color_name = palette[((group_index - 1) % #palette) + 1]
        schedule[#schedule + 1] = {
            order = entry.order,
            day = entry.day,
            performance = entry.performance,
            artist = entry.artist,
            key = entry.key,
            path = entry.path,
            name = entry.song ~= "" and entry.song or entry.marker,
            song = entry.song,
            song_en = entry.song_en,
            status = entry.status,
            detail = entry.detail,
            duration = entry.duration,
            position = position,
            slots = slots,
            marker_name = entry.marker,
            group_index = group_index,
            color_name = color_name,
            is_group_start = is_group_start,
            group_marker_name = is_group_start and entry.artist or nil,
        }

        position = position + slots * slot_seconds
        previous_day = entry.day
        previous_performance = entry.performance
    end

    return schedule, nil
end

return Core
