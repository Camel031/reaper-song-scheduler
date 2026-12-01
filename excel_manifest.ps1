param(
    [Parameter(Mandatory = $true)][string]$WorkbookPath,
    [Parameter(Mandatory = $true)][string]$WorktrackRoot,
    [Parameter(Mandatory = $true)][string]$ManifestPath,
    [Parameter(Mandatory = $true)][string]$OverridesPath,
    [Parameter(Mandatory = $true)][string]$DiagnosticsPath
)

$ErrorActionPreference = "Stop"

function ConvertFrom-CodePoints {
    param([Parameter(Mandatory = $true)][int[]]$Values)

    return -join [char[]]$Values
}

function Get-ZipEntryText {
    param(
        [Parameter(Mandatory = $true)]$Archive,
        [Parameter(Mandatory = $true)][string]$EntryName,
        [switch]$Optional
    )

    $entry = $Archive.GetEntry($EntryName)
    if ($null -eq $entry) {
        if ($Optional) {
            return $null
        }
        throw "Workbook entry is missing: $EntryName"
    }

    $stream = $entry.Open()
    $reader = New-Object System.IO.StreamReader(
        $stream,
        [System.Text.Encoding]::UTF8,
        $true
    )
    try {
        return $reader.ReadToEnd()
    } finally {
        $reader.Dispose()
        $stream.Dispose()
    }
}

function Get-ColumnIndex {
    param([Parameter(Mandatory = $true)][string]$CellReference)

    $letters = [regex]::Match($CellReference, "^[A-Za-z]+").Value.ToUpperInvariant()
    if ([string]::IsNullOrWhiteSpace($letters)) {
        throw "Cell reference has no column: $CellReference"
    }

    $index = 0
    foreach ($character in $letters.ToCharArray()) {
        $index = ($index * 26) + ([int]$character - [int][char]"A" + 1)
    }
    return $index
}

function Get-NodeText {
    param([Parameter(Mandatory = $true)]$Node)

    $textNodes = @($Node.SelectNodes(".//*[local-name()='t']"))
    if ($textNodes.Count -eq 0) {
        return ""
    }
    return (($textNodes | ForEach-Object { $_.InnerText }) -join "")
}

function Get-WorksheetRows {
    param(
        [Parameter(Mandatory = $true)]$Archive,
        [Parameter(Mandatory = $true)][string]$SheetName
    )

    [xml]$workbookXml = Get-ZipEntryText -Archive $Archive -EntryName "xl/workbook.xml"
    [xml]$relationshipsXml = Get-ZipEntryText -Archive $Archive -EntryName "xl/_rels/workbook.xml.rels"
    $sheetNode = @($workbookXml.SelectNodes("//*[local-name()='sheet']")) |
        Where-Object { $_.GetAttribute("name") -eq $SheetName } |
        Select-Object -First 1
    if ($null -eq $sheetNode) {
        throw "Worksheet was not found."
    }

    $relationshipAttribute = @($sheetNode.Attributes) |
        Where-Object { $_.LocalName -eq "id" } |
        Select-Object -First 1
    if ($null -eq $relationshipAttribute) {
        throw "Worksheet relationship id is missing."
    }

    $relationshipNode = @($relationshipsXml.SelectNodes("//*[local-name()='Relationship']")) |
        Where-Object { $_.GetAttribute("Id") -eq $relationshipAttribute.Value } |
        Select-Object -First 1
    if ($null -eq $relationshipNode) {
        throw "Worksheet relationship target is missing."
    }

    $target = $relationshipNode.GetAttribute("Target").Replace("\", "/")
    if ($target.StartsWith("/")) {
        $sheetEntryName = $target.TrimStart("/")
    } else {
        $sheetEntryName = "xl/" + $target.TrimStart("./")
    }
    [xml]$sheetXml = Get-ZipEntryText -Archive $Archive -EntryName $sheetEntryName

    $sharedStrings = @()
    $sharedStringsText = Get-ZipEntryText -Archive $Archive -EntryName "xl/sharedStrings.xml" -Optional
    if ($null -ne $sharedStringsText) {
        [xml]$sharedStringsXml = $sharedStringsText
        $sharedStrings = @(
            $sharedStringsXml.SelectNodes("//*[local-name()='si']") |
                ForEach-Object { Get-NodeText -Node $_ }
        )
    }

    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($rowNode in @($sheetXml.SelectNodes("//*[local-name()='sheetData']/*[local-name()='row']"))) {
        $values = @("", "", "", "", "", "", "")
        foreach ($cellNode in @($rowNode.SelectNodes("./*[local-name()='c']"))) {
            $columnIndex = Get-ColumnIndex -CellReference $cellNode.GetAttribute("r")
            if ($columnIndex -lt 1 -or $columnIndex -gt 7) {
                continue
            }

            $cellType = $cellNode.GetAttribute("t")
            $value = ""
            if ($cellType -eq "inlineStr") {
                $value = Get-NodeText -Node $cellNode
            } else {
                $valueNode = $cellNode.SelectSingleNode("./*[local-name()='v']")
                if ($null -ne $valueNode) {
                    if ($cellType -eq "s") {
                        $sharedIndex = [int]$valueNode.InnerText
                        if ($sharedIndex -lt 0 -or $sharedIndex -ge $sharedStrings.Count) {
                            throw "Shared string index is out of range."
                        }
                        $value = [string]$sharedStrings[$sharedIndex]
                    } else {
                        $value = [string]$valueNode.InnerText
                    }
                }
            }
            $values[$columnIndex - 1] = $value
        }
        $rows.Add($values)
    }
    return $rows
}

function Get-PerformanceKeyFromPath {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$FilePath
    )

    $relativePath = $FilePath.Substring($Root.TrimEnd("\", "/").Length).TrimStart("\", "/")
    foreach ($segment in $relativePath -split "[\\/]") {
        $match = [regex]::Match($segment, "^([12])-0?(\d+)\.")
        if ($match.Success) {
            return "D$($match.Groups[1].Value)-$([int]$match.Groups[2].Value)"
        }
    }
    return $null
}

function Get-LeadingFileIndex {
    param([Parameter(Mandatory = $true)][string]$FileName)

    $match = [regex]::Match($FileName, "^\s*0*(\d+)(?:[._\s+]|$)")
    if (-not $match.Success) {
        return $null
    }
    return [int]$match.Groups[1].Value
}

function ConvertTo-NormalizedSongName {
    param([AllowEmptyString()][string]$Value)

    $normalized = [System.IO.Path]::GetFileNameWithoutExtension([string]$Value).ToLowerInvariant()
    $normalized = [regex]::Replace($normalized, "\(\s*\d{1,2}[_:]\d{2}\s*\)", "")
    $normalized = [regex]::Replace(
        $normalized,
        "\b(mmm|mmo|kala|live|mixdown|adm|rough|demo|mastered|master|version|v\d+)\b",
        "",
        [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
    )
    return [regex]::Replace($normalized, "[^\p{L}\p{Nd}]", "")
}

function Get-MediaFilesByPerformance {
    param([Parameter(Mandatory = $true)][string]$Root)

    $supportedExtensions = @(
        ".wav", ".wave", ".mp3", ".mp4", ".m4a", ".aac",
        ".aif", ".aiff", ".flac", ".ogg", ".opus"
    )
    $groups = @{}
    foreach ($file in Get-ChildItem -LiteralPath $Root -File -Recurse) {
        if ($supportedExtensions -notcontains $file.Extension.ToLowerInvariant()) {
            continue
        }
        $performance = Get-PerformanceKeyFromPath -Root $Root -FilePath $file.FullName
        if ($null -eq $performance) {
            continue
        }
        if (-not $groups.ContainsKey($performance)) {
            $groups[$performance] = New-Object System.Collections.Generic.List[string]
        }
        $groups[$performance].Add($file.FullName)
    }
    return $groups
}

function Get-Overrides {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Root
    )

    $overrides = @{}
    if (-not (Test-Path -LiteralPath $Path)) {
        return $overrides
    }
    foreach ($record in @(Import-Csv -LiteralPath $Path -Delimiter "`t")) {
        $key = [string]$record.key
        $relativePath = [string]$record.path
        if ([string]::IsNullOrWhiteSpace($key) -or [string]::IsNullOrWhiteSpace($relativePath)) {
            continue
        }
        $candidate = if ([System.IO.Path]::IsPathRooted($relativePath)) {
            $relativePath
        } else {
            Join-Path $Root $relativePath
        }
        $overrides[$key] = [System.IO.Path]::GetFullPath($candidate)
    }
    return $overrides
}

function Get-TitleMatches {
    param(
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][string[]]$Files,
        [AllowEmptyString()][string]$Song,
        [AllowEmptyString()][string]$SongEnglish
    )

    $songNames = @(
        (ConvertTo-NormalizedSongName -Value $Song),
        (ConvertTo-NormalizedSongName -Value $SongEnglish)
    ) | Where-Object { $_.Length -ge 2 } | Select-Object -Unique
    if ($songNames.Count -eq 0) {
        return @()
    }

    return @(
        $Files | Where-Object {
            $fileName = ConvertTo-NormalizedSongName -Value ([System.IO.Path]::GetFileName($_))
            $matched = $false
            foreach ($songName in $songNames) {
                if ($fileName.Contains($songName) -or $songName.Contains($fileName)) {
                    $matched = $true
                    break
                }
            }
            $matched
        }
    )
}

function Resolve-Worktrack {
    param(
        [Parameter(Mandatory = $true)]$Entry,
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][string[]]$Files,
        [Parameter(Mandatory = $true)][hashtable]$Overrides,
        [Parameter(Mandatory = $true)][int]$PerformanceEntryCount,
        [Parameter(Mandatory = $true)][string]$MissingPhrase,
        [Parameter(Mandatory = $true)][string]$CompliantPhrase
    )

    $Files = @($Files)
    if ([string]$Entry.excel_status -like "*$MissingPhrase*") {
        return [pscustomobject]@{
            path = ""
            status = "MISSING"
            detail = [string]$Entry.excel_status
        }
    }

    if ($Overrides.ContainsKey($Entry.key)) {
        $overridePath = [string]$Overrides[$Entry.key]
        if (-not (Test-Path -LiteralPath $overridePath -PathType Leaf)) {
            return [pscustomobject]@{
                path = ""
                status = "MISSING"
                detail = "Override path does not exist."
            }
        }
        $overrideStatus = if ($Entry.is_combined) { "COMBINED" } elseif (
            ([string]$Entry.excel_status).StartsWith($CompliantPhrase) -or
            [string]$Entry.excel_status -eq "OK"
        ) { "MATCHED" } else { "WARNING" }
        return [pscustomobject]@{
            path = $overridePath
            status = $overrideStatus
            detail = "Matched by override."
        }
    }

    $firstMarker = ([string]$Entry.marker -split "\+")[0]
    $markerMatch = [regex]::Match($firstMarker, "^S0*(\d+)$")
    $targetIndex = if ($markerMatch.Success) { [int]$markerMatch.Groups[1].Value } else { $null }
    $directCandidates = @()
    if ($null -ne $targetIndex) {
        $directCandidates = @(
            $Files | Where-Object {
                (Get-LeadingFileIndex -FileName ([System.IO.Path]::GetFileName($_))) -eq $targetIndex
            }
        )
    }

    $candidate = $null
    $ambiguous = $false
    if ($directCandidates.Count -eq 1) {
        $candidate = $directCandidates[0]
    } elseif ($directCandidates.Count -gt 1) {
        $titleMatches = @(Get-TitleMatches `
            -Files $directCandidates `
            -Song ([string]$Entry.song) `
            -SongEnglish ([string]$Entry.song_en))
        if ($titleMatches.Count -eq 1) {
            $candidate = $titleMatches[0]
        } else {
            $ambiguous = $true
        }
    } else {
        $titleMatches = @(Get-TitleMatches `
            -Files $Files `
            -Song ([string]$Entry.song) `
            -SongEnglish ([string]$Entry.song_en))
        if ($titleMatches.Count -eq 1) {
            $candidate = $titleMatches[0]
        } elseif ($titleMatches.Count -gt 1) {
            $ambiguous = $true
        } elseif ($Files.Count -eq 1 -and $PerformanceEntryCount -eq 1) {
            $candidate = $Files[0]
        }
    }

    if ($ambiguous) {
        return [pscustomobject]@{
            path = ""
            status = "AMBIGUOUS"
            detail = "Multiple worktracks match this entry."
        }
    }
    if ($null -eq $candidate) {
        return [pscustomobject]@{
            path = ""
            status = "MISSING"
            detail = "No worktrack matches this entry."
        }
    }

    $resolvedStatus = if ($Entry.is_combined) {
        "COMBINED"
    } elseif (
        ([string]$Entry.excel_status).StartsWith($CompliantPhrase) -or
        [string]$Entry.excel_status -eq "OK"
    ) {
        "MATCHED"
    } else {
        "WARNING"
    }
    return [pscustomobject]@{
        path = [string]$candidate
        status = $resolvedStatus
        detail = [string]$Entry.excel_status
    }
}

function ConvertTo-TsvField {
    param([AllowEmptyString()][string]$Value)

    return [regex]::Replace([string]$Value, "[`t`r`n]+", " ").Trim()
}

function Write-Utf8NoBom {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string[]]$Lines
    )

    $directory = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    [System.IO.File]::WriteAllLines(
        $Path,
        $Lines,
        (New-Object System.Text.UTF8Encoding($false))
    )
}

try {
    if (-not (Test-Path -LiteralPath $WorkbookPath -PathType Leaf)) {
        throw "Workbook does not exist."
    }
    if (-not (Test-Path -LiteralPath $WorktrackRoot -PathType Container)) {
        throw "Worktrack root does not exist."
    }

    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $sheetName = ConvertFrom-CodePoints -Values @(0x6B4C, 0x55AE, 0x6574, 0x7406)
    $performanceHeader = ConvertFrom-CodePoints -Values @(0x6F14, 0x51FA, 0x7DE8, 0x865F)
    $songIndexHeader = ConvertFrom-CodePoints -Values @(0x6B4C, 0x66F2, 0x7DE8, 0x865F)
    $combinedPhrase = ConvertFrom-CodePoints -Values @(0x5408, 0x4F75, 0x5DE5, 0x4F5C, 0x5E36)
    $missingPhrase = ConvertFrom-CodePoints -Values @(0x7F3A, 0x5C11, 0x5DE5, 0x4F5C, 0x5E36)
    $compliantPhrase = ConvertFrom-CodePoints -Values @(0x7B26, 0x5408)

    $archive = [System.IO.Compression.ZipFile]::OpenRead($WorkbookPath)
    try {
        $worksheetRows = Get-WorksheetRows -Archive $archive -SheetName $sheetName
    } finally {
        $archive.Dispose()
    }

    $headerIndex = -1
    for ($index = 0; $index -lt $worksheetRows.Count; $index += 1) {
        if (
            [string]$worksheetRows[$index][2] -eq $performanceHeader -and
            [string]$worksheetRows[$index][3] -eq $songIndexHeader
        ) {
            $headerIndex = $index
            break
        }
    }
    if ($headerIndex -lt 0) {
        throw "Song list header was not found."
    }

    $sourceRows = New-Object System.Collections.Generic.List[object]
    for ($index = $headerIndex + 1; $index -lt $worksheetRows.Count; $index += 1) {
        $row = $worksheetRows[$index]
        $performance = ([string]$row[2]).Trim()
        $marker = ([string]$row[3]).Trim()
        if ([string]::IsNullOrWhiteSpace($performance) -and [string]::IsNullOrWhiteSpace($marker)) {
            continue
        }
        if ([string]::IsNullOrWhiteSpace($performance) -or [string]::IsNullOrWhiteSpace($marker)) {
            throw "Song row is missing performance or marker."
        }
        $sourceRows.Add([pscustomobject]@{
            artist = ([string]$row[0]).Trim()
            artist_en = ([string]$row[1]).Trim()
            performance = $performance
            marker = $marker
            song = ([string]$row[4]).Trim()
            song_en = ([string]$row[5]).Trim()
            excel_status = ([string]$row[6]).Trim()
        })
    }

    $entries = New-Object System.Collections.Generic.List[object]
    $index = 0
    while ($index -lt $sourceRows.Count) {
        $row = $sourceRows[$index]
        $combinedMarker = $null
        if ([string]$row.excel_status -like "*$combinedPhrase*") {
            $combinedMatch = [regex]::Match([string]$row.excel_status, "S\d+\s*[+＋]\s*S\d+")
            if ($combinedMatch.Success) {
                $combinedMarker = [regex]::Replace($combinedMatch.Value, "\s*[+＋]\s*", "+")
            }
        }

        $isCombined = $false
        $song = [string]$row.song
        $songEnglish = [string]$row.song_en
        $marker = [string]$row.marker
        if ($null -ne $combinedMarker) {
            $combinedParts = $combinedMarker -split "\+"
            if (
                $marker -eq $combinedParts[0] -and
                $index + 1 -lt $sourceRows.Count -and
                [string]$sourceRows[$index + 1].performance -eq [string]$row.performance -and
                [string]$sourceRows[$index + 1].marker -eq $combinedParts[1]
            ) {
                $isCombined = $true
                $marker = $combinedMarker
                $song = "$song + $([string]$sourceRows[$index + 1].song)"
                $songEnglish = "$songEnglish + $([string]$sourceRows[$index + 1].song_en)"
                $index += 1
            }
        }

        $entries.Add([pscustomobject]@{
            day = ([string]$row.performance -split "-")[0]
            performance = [string]$row.performance
            artist = [string]$row.artist
            key = "$([string]$row.performance)|$marker"
            marker = $marker
            song = $song
            song_en = $songEnglish
            excel_status = [string]$row.excel_status
            is_combined = $isCombined
        })
        $index += 1
    }

    $duplicateKeys = @(
        $entries |
            Group-Object -Property key |
            Where-Object { $_.Count -gt 1 }
    )
    if ($duplicateKeys.Count -gt 0) {
        throw "Manifest contains duplicate schedule keys."
    }

    $performanceCounts = @{}
    foreach ($entry in $entries) {
        if (-not $performanceCounts.ContainsKey($entry.performance)) {
            $performanceCounts[$entry.performance] = 0
        }
        $performanceCounts[$entry.performance] += 1
    }
    $filesByPerformance = Get-MediaFilesByPerformance -Root $WorktrackRoot
    $overrides = Get-Overrides -Path $OverridesPath -Root $WorktrackRoot

    $manifestRows = New-Object System.Collections.Generic.List[object]
    for ($entryIndex = 0; $entryIndex -lt $entries.Count; $entryIndex += 1) {
        $entry = $entries[$entryIndex]
        $files = if ($filesByPerformance.ContainsKey($entry.performance)) {
            [string[]]$filesByPerformance[$entry.performance].ToArray()
        } else {
            [string[]]@()
        }
        $resolved = Resolve-Worktrack `
            -Entry $entry `
            -Files $files `
            -Overrides $overrides `
            -PerformanceEntryCount $performanceCounts[$entry.performance] `
            -MissingPhrase $missingPhrase `
            -CompliantPhrase $compliantPhrase
        $manifestRows.Add([pscustomobject]@{
            order = $entryIndex + 1
            day = $entry.day
            performance = $entry.performance
            artist = $entry.artist
            key = $entry.key
            marker = $entry.marker
            song = $entry.song
            song_en = $entry.song_en
            path = $resolved.path
            status = $resolved.status
            detail = $resolved.detail
        })
    }

    $lines = New-Object System.Collections.Generic.List[string]
    $headers = @(
        "order", "day", "performance", "artist", "key", "marker",
        "song", "song_en", "path", "status", "detail"
    )
    $lines.Add(($headers -join "`t"))
    foreach ($record in $manifestRows) {
        $fields = foreach ($header in $headers) {
            ConvertTo-TsvField -Value ([string]$record.$header)
        }
        $lines.Add(($fields -join "`t"))
    }

    $temporaryManifestPath = "$ManifestPath.tmp"
    Write-Utf8NoBom -Path $temporaryManifestPath -Lines $lines.ToArray()
    Move-Item -LiteralPath $temporaryManifestPath -Destination $ManifestPath -Force
    Write-Utf8NoBom -Path $DiagnosticsPath -Lines @(
        "Manifest conversion completed.",
        "Entries: $($manifestRows.Count)"
    )
    exit 0
} catch {
    try {
        Write-Utf8NoBom -Path $DiagnosticsPath -Lines @(
            "Manifest conversion failed.",
            $_.Exception.Message,
            $_.ScriptStackTrace
        )
    } catch {
    }
    Write-Error $_.Exception.Message
    exit 1
}
