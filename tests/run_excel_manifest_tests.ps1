$ErrorActionPreference = "Stop"

function Assert-Equal {
    param(
        [Parameter(Mandatory = $true)]$Actual,
        [Parameter(Mandatory = $true)]$Expected,
        [Parameter(Mandatory = $true)][string]$Message
    )

    if ($Actual -ne $Expected) {
        throw "$Message. Expected '$Expected', got '$Actual'."
    }
}

function New-ZipEntry {
    param(
        [Parameter(Mandatory = $true)]$Archive,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Content
    )

    $entry = $Archive.CreateEntry($Name)
    $stream = $entry.Open()
    $writer = New-Object System.IO.StreamWriter(
        $stream,
        (New-Object System.Text.UTF8Encoding($false))
    )
    try {
        $writer.Write($Content)
    } finally {
        $writer.Dispose()
        $stream.Dispose()
    }
}

function ConvertTo-InlineCell {
    param(
        [Parameter(Mandatory = $true)][string]$Reference,
        [AllowEmptyString()][string]$Value
    )

    $escaped = [System.Security.SecurityElement]::Escape($Value)
    return "<c r=`"$Reference`" t=`"inlineStr`"><is><t>$escaped</t></is></c>"
}

function New-TestWorkbook {
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $sheetName = -join [char[]](0x6B4C, 0x55AE, 0x6574, 0x7406)
    $headers = @(
        (-join [char[]](0x85DD, 0x4EBA, 0x540D)),
        (-join [char[]](0x85DD, 0x4EBA, 0x540D, 0x82F1, 0x6587)),
        (-join [char[]](0x6F14, 0x51FA, 0x7DE8, 0x865F)),
        (-join [char[]](0x6B4C, 0x66F2, 0x7DE8, 0x865F)),
        (-join [char[]](0x6B4C, 0x66F2, 0x540D)),
        (-join [char[]](0x6B4C, 0x66F2, 0x82F1, 0x6587, 0x540D)),
        (-join [char[]](0x5DE5, 0x4F5C, 0x5E36, 0x662F, 0x5426, 0x7B26, 0x5408))
    )
    $combinedStatus = "S02+S03 " + (-join [char[]](0x5408, 0x4F75, 0x5DE5, 0x4F5C, 0x5E36))
    $missingStatus = -join [char[]](0x7F3A, 0x5C11, 0x5DE5, 0x4F5C, 0x5E36)
    $rows = @(
        @("Test Song List", "", "", "", "", "", ""),
        @("Generated fixture", "", "", "", "", "", ""),
        $headers,
        @("Artist A", "Artist A", "D1-1", "S01", "Intro", "Intro", "OK"),
        @("Artist A", "Artist A", "D1-1", "S02", "Song A", "Song A", $combinedStatus),
        @("Artist A", "Artist A", "D1-1", "S03", "Song B", "Song B", $combinedStatus),
        @("Missing Artist", "Missing Artist", "D1-2", "S01", "Missing Song", "Missing Song", $missingStatus),
        @("TEST", "TEST", "D2-1", "S01", "Day Two", "Day Two", "OK")
    )
    $rowXml = New-Object System.Collections.Generic.List[string]
    for ($rowIndex = 0; $rowIndex -lt $rows.Count; $rowIndex += 1) {
        $cellXml = New-Object System.Collections.Generic.List[string]
        for ($columnIndex = 0; $columnIndex -lt 7; $columnIndex += 1) {
            $reference = "$([char](65 + $columnIndex))$($rowIndex + 1)"
            $cellXml.Add((ConvertTo-InlineCell -Reference $reference -Value ([string]$rows[$rowIndex][$columnIndex])))
        }
        $rowXml.Add("<row r=`"$($rowIndex + 1)`">$($cellXml -join '')</row>")
    }

    $contentTypes = @"
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
  <Default Extension="xml" ContentType="application/xml"/>
  <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
  <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
</Types>
"@
    $rootRelationships = @"
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
</Relationships>
"@
    $workbookXml = @"
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets><sheet name="$sheetName" sheetId="1" r:id="rId1"/></sheets>
</workbook>
"@
    $workbookRelationships = @"
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
</Relationships>
"@
    $sheetXml = @"
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <dimension ref="A1:G8"/>
  <sheetData>$($rowXml -join '')</sheetData>
</worksheet>
"@

    $archive = [System.IO.Compression.ZipFile]::Open(
        $Path,
        [System.IO.Compression.ZipArchiveMode]::Create
    )
    try {
        New-ZipEntry -Archive $archive -Name "[Content_Types].xml" -Content $contentTypes
        New-ZipEntry -Archive $archive -Name "_rels/.rels" -Content $rootRelationships
        New-ZipEntry -Archive $archive -Name "xl/workbook.xml" -Content $workbookXml
        New-ZipEntry -Archive $archive -Name "xl/_rels/workbook.xml.rels" -Content $workbookRelationships
        New-ZipEntry -Archive $archive -Name "xl/worksheets/sheet1.xml" -Content $sheetXml
    } finally {
        $archive.Dispose()
    }
}

$projectRoot = Split-Path -Parent $PSScriptRoot
$converterPath = Join-Path $projectRoot "excel_manifest.ps1"
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("reaper-song-scheduler-" + [guid]::NewGuid().ToString("N"))
$resolvedTempRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
$resolvedTestRoot = [System.IO.Path]::GetFullPath($testRoot)
if (-not $resolvedTestRoot.StartsWith($resolvedTempRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Test directory must stay inside the system temporary directory."
}

try {
    New-Item -ItemType Directory -Path $testRoot -Force | Out-Null
    $workbookPath = Join-Path $testRoot "song-list.xlsx"
    $worktrackRoot = Join-Path $testRoot "worktracks"
    $manifestPath = Join-Path $testRoot "manifest.tsv"
    $diagnosticsPath = Join-Path $testRoot "diagnostics.txt"
    $overridesPath = Join-Path $testRoot "overrides.tsv"
    New-TestWorkbook -Path $workbookPath

    $dayOneFolder = Join-Path $worktrackRoot "DAY ONE 0801\1-1. Artist A"
    $dayTwoFolder = Join-Path $worktrackRoot "DAY TWO 0802\2-1. TEST"
    New-Item -ItemType Directory -Path $dayOneFolder -Force | Out-Null
    New-Item -ItemType Directory -Path $dayTwoFolder -Force | Out-Null
    New-Item -ItemType File -Path (Join-Path $dayOneFolder "01. Intro.wav") -Force | Out-Null
    New-Item -ItemType File -Path (Join-Path $dayOneFolder "02. Song A + Song B.wav") -Force | Out-Null
    $titleOnlyPath = Join-Path $dayTwoFolder "09. Day Two.wav"
    New-Item -ItemType File -Path $titleOnlyPath -Force | Out-Null
    "key`tpath" | Set-Content -LiteralPath $overridesPath -Encoding UTF8

    if (-not (Test-Path -LiteralPath $converterPath)) {
        throw "Converter does not exist: $converterPath"
    }

    & $converterPath `
        -WorkbookPath $workbookPath `
        -WorktrackRoot $worktrackRoot `
        -ManifestPath $manifestPath `
        -OverridesPath $overridesPath `
        -DiagnosticsPath $diagnosticsPath
    if ($LASTEXITCODE -ne 0) {
        throw "Converter failed with exit code $LASTEXITCODE."
    }

    $rows = @(Import-Csv -LiteralPath $manifestPath -Delimiter "`t")
    Assert-Equal -Actual $rows.Count -Expected 4 -Message "Manifest row count"
    Assert-Equal -Actual $rows[0].status -Expected "MATCHED" -Message "First row status"
    Assert-Equal -Actual $rows[1].marker -Expected "S02+S03" -Message "Combined marker"
    Assert-Equal -Actual $rows[1].status -Expected "COMBINED" -Message "Combined status"
    Assert-Equal -Actual $rows[2].status -Expected "MISSING" -Message "Missing status"
    Assert-Equal -Actual $rows[3].day -Expected "D2" -Message "Day two classification"
    Assert-Equal -Actual $rows[3].key -Expected "D2-1|S01" -Message "Day two key"
    Assert-Equal -Actual $rows[3].path -Expected $titleOnlyPath -Message "Title-only path"

    Write-Output "PASS excel manifest conversion"
} finally {
    if (Test-Path -LiteralPath $testRoot) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force
    }
}
