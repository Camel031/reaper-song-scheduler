local Manifest = {}

local HEADER = {
    "order",
    "day",
    "performance",
    "artist",
    "key",
    "marker",
    "song",
    "song_en",
    "path",
    "status",
    "detail",
}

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

local function validate_header(columns)
    if #columns ~= #HEADER then
        return nil, string.format(
            "Manifest header has %d columns; expected %d.",
            #columns,
            #HEADER
        )
    end

    for index, expected in ipairs(HEADER) do
        if columns[index] ~= expected then
            return nil, string.format(
                "Manifest header column %d must be '%s'.",
                index,
                expected
            )
        end
    end

    return true, nil
end

function Manifest.parse_tsv(text)
    if type(text) ~= "string" or text == "" then
        return nil, "Manifest is empty."
    end

    local lines = split_preserving_empty(text, "\n")
    while #lines > 0 and lines[#lines] == "" do
        table.remove(lines)
    end
    if #lines == 0 then
        return nil, "Manifest is empty."
    end

    for index, line in ipairs(lines) do
        lines[index] = string.gsub(line, "\r$", "")
    end

    local header_ok, header_error = validate_header(split_preserving_empty(lines[1], "\t"))
    if not header_ok then
        return nil, header_error
    end

    local entries = {}
    local seen_keys = {}

    for line_number = 2, #lines do
        local columns = split_preserving_empty(lines[line_number], "\t")
        if #columns ~= #HEADER then
            return nil, string.format(
                "Manifest row %d has %d columns; expected %d.",
                line_number,
                #columns,
                #HEADER
            )
        end

        local order = tonumber(columns[1])
        if not order or order < 1 or order % 1 ~= 0 then
            return nil, string.format("Manifest row %d has an invalid order.", line_number)
        end
        if columns[2] == "" or columns[3] == "" or columns[5] == "" or columns[6] == "" then
            return nil, string.format(
                "Manifest row %d is missing a required field.",
                line_number
            )
        end
        if seen_keys[columns[5]] then
            return nil, string.format(
                "Manifest row %d has duplicate key '%s'.",
                line_number,
                columns[5]
            )
        end
        seen_keys[columns[5]] = true

        entries[#entries + 1] = {
            order = order,
            day = columns[2],
            performance = columns[3],
            artist = columns[4],
            key = columns[5],
            marker = columns[6],
            song = columns[7],
            song_en = columns[8],
            path = columns[9],
            status = columns[10],
            detail = columns[11],
        }
    end

    return entries, nil
end

function Manifest.load(path)
    if type(path) ~= "string" or path == "" then
        return nil, "Manifest path is required."
    end

    local file, open_error = io.open(path, "rb")
    if not file then
        return nil, string.format("Could not open manifest: %s", tostring(open_error))
    end

    local text = file:read("*a")
    local close_ok, close_error = file:close()
    if not close_ok then
        return nil, string.format("Could not close manifest: %s", tostring(close_error))
    end

    return Manifest.parse_tsv(text)
end

return Manifest
