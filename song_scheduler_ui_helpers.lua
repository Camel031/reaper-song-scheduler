local Helpers = {}

local function trim(value)
    return value:match("^%s*(.-)%s*$")
end

local function is_absolute_path(path)
    return path:match("^%a:[/\\]") ~= nil
        or path:match("^[/\\][/\\]") ~= nil
        or path:sub(1, 1) == "/"
end

function Helpers.parse_file_selection(raw_value)
    local parts = {}
    for part in tostring(raw_value or ""):gmatch("([^|]+)") do
        local cleaned = trim(part)
        if cleaned ~= "" then
            table.insert(parts, cleaned)
        end
    end

    if #parts < 2 or is_absolute_path(parts[2]) then
        return parts
    end

    local directory = parts[1]:gsub("[/\\]+$", "")
    local separator = directory:find("\\", 1, true) and "\\" or "/"
    local paths = {}
    for index = 2, #parts do
        table.insert(paths, directory .. separator .. parts[index])
    end
    return paths
end

function Helpers.choose_audio_paths(api, title, initial_path, extension_list)
    if api.GetUserFileName then
        local call_ok, accepted, raw_paths = pcall(
            api.GetUserFileName,
            2,
            title,
            initial_path,
            extension_list
        )
        if not call_ok then
            return nil, "Could not open the file picker: " .. tostring(accepted)
        end
        if not accepted then
            return {}, nil
        end
        return Helpers.parse_file_selection(raw_paths), nil
    end

    if api.GetUserFileNameForRead then
        local call_ok, accepted, path = pcall(
            api.GetUserFileNameForRead,
            initial_path,
            title,
            ""
        )
        if not call_ok then
            return nil, "Could not open the file picker: " .. tostring(accepted)
        end
        if not accepted then
            return {}, nil
        end
        return { path }, nil
    end

    return nil, "This REAPER version does not provide a supported file picker."
end

function Helpers.move_item(values, index, direction)
    if #values == 0 then
        return nil
    end

    local current = math.max(1, math.min(#values, tonumber(index) or 1))
    local target = math.max(1, math.min(#values, current + direction))
    if target ~= current then
        values[current], values[target] = values[target], values[current]
    end
    return target
end

function Helpers.format_time(seconds)
    local total_seconds = math.max(0, math.floor(tonumber(seconds) or 0))
    local hours = math.floor(total_seconds / 3600)
    local minutes = math.floor((total_seconds % 3600) / 60)
    local remaining_seconds = total_seconds % 60
    return string.format("%02d:%02d:%02d", hours, minutes, remaining_seconds)
end

function Helpers.basename(path)
    return tostring(path or ""):match("([^/\\]+)$") or tostring(path or "")
end

function Helpers.quote_windows_argument(value)
    value = tostring(value or "")
    local result = { '"' }
    local backslashes = 0

    for index = 1, #value do
        local character = value:sub(index, index)
        if character == "\\" then
            backslashes = backslashes + 1
        elseif character == '"' then
            result[#result + 1] = string.rep("\\", backslashes * 2 + 1)
            result[#result + 1] = '"'
            backslashes = 0
        else
            result[#result + 1] = string.rep("\\", backslashes)
            result[#result + 1] = character
            backslashes = 0
        end
    end

    result[#result + 1] = string.rep("\\", backslashes * 2)
    result[#result + 1] = '"'
    return table.concat(result)
end

function Helpers.build_converter_command(powershell_path, script_path, paths)
    local parts = {
        Helpers.quote_windows_argument(powershell_path),
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        Helpers.quote_windows_argument(script_path),
    }
    local names = {
        "WorkbookPath",
        "WorktrackRoot",
        "ManifestPath",
        "OverridesPath",
        "DiagnosticsPath",
    }
    for _, name in ipairs(names) do
        parts[#parts + 1] = "-" .. name
        parts[#parts + 1] = Helpers.quote_windows_argument(paths[name])
    end
    return table.concat(parts, " ")
end

function Helpers.parse_exec_process_result(value)
    if type(value) ~= "string" then
        return nil, "REAPER could not start the manifest converter."
    end

    local first_line, output = value:match("^([^\r\n]+)\r?\n?(.*)$")
    local exit_code = tonumber(first_line)
    if not exit_code then
        return nil, "The manifest converter returned an invalid process result."
    end
    return exit_code, output
end

function Helpers.queue_apply(state, preview, mode)
    if state.applying then
        return false
    end

    state.applying = true
    state.pending_apply = {
        preview = preview,
        mode = mode,
        wait_frames = 1,
    }
    return true
end

function Helpers.take_pending_apply(state)
    local pending = state.pending_apply
    if not pending then
        return nil
    end
    if pending.wait_frames > 0 then
        pending.wait_frames = pending.wait_frames - 1
        return nil
    end

    state.pending_apply = nil
    return pending
end

return Helpers
