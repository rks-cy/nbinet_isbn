#Requires -Version 3.0
<#
.SYNOPSIS
    Phase 2: MARC plain-text → CSV exporter (multi-source merge)
.DESCRIPTION
    Reads per-source {ISBN}.{source}.txt files (or legacy {ISBN}.txt) produced
    by scrape.ps1, merges fields by sources.conf ORDER (first non-empty wins),
    maps fields using fields.conf, and writes marc_output.csv (UTF-8 BOM).
#>
param(
    [string]$IsbnFile     = ".\isbn.csv",
    [string]$InputDir     = ".\grabbed_isbn",
    [string]$FieldsConf   = ".\fields.conf",
    [string]$SourcesConf  = ".\sources.conf",
    [string]$OutputCsv    = ".\marc_output.csv",
    [string]$UnihanFile   = ".\data\Unihan_DictionaryLikeData.txt"
)

$ErrorActionPreference = 'Continue'

# ---------------------------------------------------------------------------
# Resolve paths relative to script location
# ---------------------------------------------------------------------------
function Resolve-ScriptPath {
    param([string]$Path)
    $Path = $Path.Trim('"').Trim()
    if ([System.IO.Path]::IsPathRooted($Path)) { return $Path }
    return [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot $Path))
}

$IsbnFile    = Resolve-ScriptPath $IsbnFile
$InputDir    = Resolve-ScriptPath $InputDir
$FieldsConf  = Resolve-ScriptPath $FieldsConf
$SourcesConf = Resolve-ScriptPath $SourcesConf
$OutputCsv   = Resolve-ScriptPath $OutputCsv
$UnihanFile  = Resolve-ScriptPath $UnihanFile
$LogPath     = Join-Path $PSScriptRoot 'parse.log'

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
$logLines = [System.Collections.ArrayList]::new()

function Write-ParseLog {
    param([string]$Level, [string]$Isbn, [string]$Message)
    $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $entry = "[$ts] [$Level] $($Isbn): $Message"
    [void]$logLines.Add($entry)
    Write-Host $entry
}

# ---------------------------------------------------------------------------
# Dot-source libraries
# ---------------------------------------------------------------------------
$marcLibPath = Join-Path $PSScriptRoot 'lib\marc_parse.ps1'
if (-not (Test-Path $marcLibPath)) {
    Write-Host "[ERROR] : 找不到 lib\marc_parse.ps1：$marcLibPath"
    exit 1
}
. $marcLibPath

$sourcesLibPath = Join-Path $PSScriptRoot 'lib\sources_conf.ps1'
if (-not (Test-Path $sourcesLibPath)) {
    Write-Host "[ERROR] : 找不到 lib\sources_conf.ps1：$sourcesLibPath"
    exit 1
}
. $sourcesLibPath

# ---------------------------------------------------------------------------
# Load Unihan Four-Corner lookup table
# ---------------------------------------------------------------------------
$script:UnihanFourCorner = @{}
if (-not (Test-Path $UnihanFile)) {
    Write-ParseLog -Level 'WARN' -Isbn '' -Message "找不到 Unihan 資料檔，作者首字四角號碼欄位將全部輸出查無結果：$UnihanFile"
} else {
    $unihanCount = 0
    foreach ($uLine in [System.IO.File]::ReadLines($UnihanFile, [System.Text.Encoding]::UTF8)) {
        # Match lines like: U+5150	kFourCornerCode	2401.0
        if ($uLine -match '^U\+([0-9A-Fa-f]+)\s+kFourCornerCode\s+(\S+)') {
            $cp = [Convert]::ToInt32($Matches[1], 16)
            # Only BMP characters (U+0000–U+FFFF) fit in a single [char]
            if ($cp -le 0xFFFF) {
                $ch = [char]$cp
                # Take only the first space-delimited code value
                $code = ($Matches[2] -split '\s+')[0]
                $script:UnihanFourCorner[$ch.ToString()] = $code
                $unihanCount++
            }
        }
    }
    Write-ParseLog -Level 'INFO' -Isbn '' -Message "Unihan 四角號碼表載入完成，共 $unihanCount 筆"
}

# ---------------------------------------------------------------------------
# Validate inputs
# ---------------------------------------------------------------------------
foreach ($f in @($IsbnFile, $FieldsConf, $SourcesConf)) {
    if (-not (Test-Path $f)) {
        Write-Host "[ERROR] : 找不到必要檔案：$f"
        exit 1
    }
}

# ---------------------------------------------------------------------------
# Parse fields.conf
# ---------------------------------------------------------------------------
Write-Host "[INFO] : 載入 fields.conf：$FieldsConf"
try {
    $fieldDefs = ConvertFrom-FieldsConf -ConfPath $FieldsConf
} catch {
    Write-Host "[ERROR] : fields.conf 解析失敗：$($_.Exception.Message)"
    exit 1
}
Write-Host "[INFO] : 欄位定義載入完成，共 $($fieldDefs.Count) 欄"

# ---------------------------------------------------------------------------
# Parse sources.conf
# ---------------------------------------------------------------------------
Write-Host "[INFO] : 載入 sources.conf：$SourcesConf"
try {
    $sourcesConfig = ConvertFrom-SourcesConf -ConfPath $SourcesConf -FieldsConfPath $FieldsConf
} catch {
    Write-Host "[ERROR] : sources.conf 解析失敗：$($_.Exception.Message)"
    exit 1
}
$sourceOrder = @($sourcesConfig.Order)
Write-Host "[INFO] : 來源順序：$($sourceOrder -join ' → ')"

# ---------------------------------------------------------------------------
# RFC 4180 CSV quoting
# ---------------------------------------------------------------------------
function Format-CsvCell {
    param([string]$Value)
    if ($Value -match '[",\r\n]') {
        return '"' + $Value.Replace('"', '""') + '"'
    }
    return $Value
}

# ---------------------------------------------------------------------------
# Load one MARC .txt into records (returns $null on failure / empty)
# ---------------------------------------------------------------------------
function Read-MarcSourceFile {
    param(
        [string]$TxtPath,
        [string]$Isbn,
        [string]$SourceLabel
    )

    if (-not (Test-Path -LiteralPath $TxtPath)) { return $null }

    $rawText = [System.IO.File]::ReadAllText($TxtPath, [System.Text.Encoding]::UTF8)
    # Strip UTF-8 BOM if present
    if ($rawText.StartsWith([char]0xFEFF)) { $rawText = $rawText.Substring(1) }

    if ([string]::IsNullOrWhiteSpace($rawText)) {
        Write-ParseLog -Level 'WARN' -Isbn $Isbn -Message "$SourceLabel .txt 存在但為空檔：$TxtPath"
        return $null
    }

    try {
        $records = ConvertFrom-MarcText -RawText $rawText
    } catch {
        Write-ParseLog -Level 'ERROR' -Isbn $Isbn -Message "$SourceLabel MARC 解析例外：$($_.Exception.Message)"
        return $null
    }

    $fmt = Get-MarcFormat -Records $records
    if ($fmt -eq $null) {
        Write-ParseLog -Level 'WARN' -Isbn $Isbn -Message "$SourceLabel 無法辨識格式，以 MARC21 處理"
    } else {
        Write-ParseLog -Level 'INFO' -Isbn $Isbn -Message "$SourceLabel 格式辨識 = $fmt"
    }

    return $records
}

# ---------------------------------------------------------------------------
# Read ISBN list
# ---------------------------------------------------------------------------
$isbnLines = [System.IO.File]::ReadAllLines($IsbnFile, [System.Text.Encoding]::UTF8)

$csvRows = [System.Collections.ArrayList]::new()

# Header row
$headerCells = $fieldDefs | ForEach-Object { Format-CsvCell -Value $_.Name }
[void]$csvRows.Add(($headerCells -join ','))

# ---------------------------------------------------------------------------
# Process each ISBN
# ---------------------------------------------------------------------------
foreach ($rawLine in $isbnLines) {
    if ([string]::IsNullOrEmpty($rawLine.Trim())) { continue }
    $parts = $rawLine.Trim().Split(',', 2)
    $registerNumber = $parts[0].Trim()
    $isbn = $parts[1].Trim() -replace '[-\s]', ''

    # Validate ISBN (10 or 13 digits, last char may be X for ISBN-10)
    if ($isbn -notmatch '^[0-9]{9}[0-9Xx]$' -and $isbn -notmatch '^\d{13}$') {
        Write-ParseLog -Level 'WARN' -Isbn $isbn -Message "ISBN 格式不合法（非 10/13 碼），跳過"
        continue
    }
    $isbn = $isbn.ToUpper()

    # ---- Load source MARC files in ORDER ---------------------------------
    # Prefer {ISBN}.{source}.txt; if none exist, fall back to legacy {ISBN}.txt
    $loadedSources = [System.Collections.ArrayList]::new()

    foreach ($srcId in $sourceOrder) {
        $txtPath = Join-Path $InputDir "$isbn.$srcId.txt"
        if (-not (Test-Path -LiteralPath $txtPath)) { continue }
        $records = Read-MarcSourceFile -TxtPath $txtPath -Isbn $isbn -SourceLabel $srcId
        if ($null -eq $records) { continue }
        [void]$loadedSources.Add(@{
            Source  = $srcId
            Records = $records
        })
    }

    if ($loadedSources.Count -eq 0) {
        $legacyPath = Join-Path $InputDir "$isbn.txt"
        if (-not (Test-Path -LiteralPath $legacyPath)) {
            Write-ParseLog -Level 'ERROR' -Isbn $isbn -Message ".txt 檔案不存在（無多來源亦無舊版）：$legacyPath"
        } else {
            $records = Read-MarcSourceFile -TxtPath $legacyPath -Isbn $isbn -SourceLabel 'legacy'
            if ($null -ne $records) {
                [void]$loadedSources.Add(@{
                    Source  = $null   # legacy: no source id → never emit 「補齊」
                    Records = $records
                })
            }
        }
    }

    $allEmpty = ($loadedSources.Count -eq 0)
    $primarySource = $null
    if (-not $allEmpty) {
        $primarySource = $loadedSources[0].Source
    }

    # ---- Build row (first non-empty across ORDER) ------------------------
    $rowCells = [System.Collections.ArrayList]::new()
    foreach ($def in $fieldDefs) {
        if ($def.Name -eq '登錄號') {
            [void]$rowCells.Add((Format-CsvCell -Value $registerNumber))
            continue
        }
        if ($allEmpty -or $def.Sources.Count -eq 0) {
            [void]$rowCells.Add('')
            continue
        }

        $val = ''
        $filledBy = $null
        foreach ($entry in $loadedSources) {
            $warnList = [System.Collections.ArrayList]::new()
            $candidate = Get-FieldValue -Records $entry.Records -FieldDef $def -WarnList ([ref]$warnList)
            foreach ($w in $warnList) {
                $srcLabel = if ($null -ne $entry.Source) { $entry.Source } else { 'legacy' }
                Write-ParseLog -Level 'WARN' -Isbn $isbn -Message "$($def.Name) [$srcLabel]: $w"
            }
            if (-not [string]::IsNullOrEmpty($candidate)) {
                $val = $candidate
                $filledBy = $entry.Source
                break
            }
        }

        # INFO when a backup (non-primary) source fills the field
        if (
            (-not [string]::IsNullOrEmpty($val)) -and
            ($null -ne $filledBy) -and
            ($null -ne $primarySource) -and
            ($filledBy -ne $primarySource)
        ) {
            Write-ParseLog -Level 'INFO' -Isbn $isbn -Message "$($def.Name) 由 $filledBy 補齊"
        }

        [void]$rowCells.Add((Format-CsvCell -Value $val))
    }

    [void]$csvRows.Add(($rowCells -join ','))
}

# ---------------------------------------------------------------------------
# Write CSV (UTF-8 with BOM)
# ---------------------------------------------------------------------------
$csvContent = ($csvRows -join "`r`n") + "`r`n"
[System.IO.File]::WriteAllText($OutputCsv, $csvContent, [System.Text.UTF8Encoding]::new($true))
Write-Host "[INFO] : CSV 輸出完成：$OutputCsv（$($csvRows.Count - 1) 筆資料）"

# ---------------------------------------------------------------------------
# Write log (overwrite, UTF-8 no BOM)
# ---------------------------------------------------------------------------
[System.IO.File]::WriteAllLines($LogPath, $logLines, [System.Text.Encoding]::UTF8)
Write-Host "[INFO] : 日誌寫入完成：$LogPath"
