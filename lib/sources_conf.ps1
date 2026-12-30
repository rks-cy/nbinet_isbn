#Requires -Version 3.0
# lib/sources_conf.ps1
# Parse and validate sources.conf (ORDER, BACKFILL_FIELDS, per-source blocks)

# ---------------------------------------------------------------------------
# ConvertFrom-SourcesConf
# Returns hashtable:
#   Order           string[]   — query order (source ids)
#   BackfillFields  string[]   — core fields that trigger backfill (empty = whole-record backup only)
#   Sources         hashtable  — id -> @{ Id; Name; Type; BaseUrl; Vid; MinDelayMs; MaxDelayMs }
# ---------------------------------------------------------------------------
function ConvertFrom-SourcesConf {
    param(
        [Parameter(Mandatory = $true)][string]$ConfPath,
        [Parameter(Mandatory = $true)][string]$FieldsConfPath
    )

    if (-not (Test-Path -LiteralPath $ConfPath)) {
        throw "找不到 sources.conf：$ConfPath"
    }
    if (-not (Test-Path -LiteralPath $FieldsConfPath)) {
        throw "找不到 fields.conf：$FieldsConfPath"
    }

    if (-not (Get-Command ConvertFrom-FieldsConf -ErrorAction SilentlyContinue)) {
        . (Join-Path $PSScriptRoot 'marc_parse.ps1')
    }

    $order = [System.Collections.ArrayList]::new()
    $backfillFields = [System.Collections.ArrayList]::new()
    $sources = @{}
    $orderSeen = $false
    $backfillSeen = $false
    $currentId = $null

    foreach ($rawLine in [System.IO.File]::ReadAllLines($ConfPath, [System.Text.Encoding]::UTF8)) {
        $line = $rawLine

        if ($line -match '^\s*#' -or [string]::IsNullOrWhiteSpace($line)) { continue }

        # Option line (exactly 4-space indent), same style as fields.conf
        if ($line -match '^    (.+)$') {
            if ($null -eq $currentId) { continue }
            $optLine = $Matches[1]
            if ($optLine -match '^#') { continue }

            if ($optLine -notmatch '^([A-Za-z_][A-Za-z0-9_]*)=(.*)$') {
                throw "sources.conf 選項格式錯誤（來源 '$currentId'）：$optLine"
            }
            $key = $Matches[1].ToUpperInvariant()
            $val = $Matches[2]

            $src = $sources[$currentId]
            switch ($key) {
                'NAME' {
                    $src.Name = $val.Trim()
                }
                'TYPE' {
                    $src.Type = $val.Trim()
                }
                'BASE_URL' {
                    $src.BaseUrl = $val.Trim()
                }
                'VID' {
                    $src.Vid = $val.Trim()
                }
                'MIN_DELAY_MS' {
                    $trimmed = $val.Trim()
                    $parsed = 0
                    if (-not [int]::TryParse($trimmed, [ref]$parsed)) {
                        throw "sources.conf 來源 '$currentId' 的 MIN_DELAY_MS 必須為整數：$val"
                    }
                    $src.MinDelayMs = $parsed
                }
                'MAX_DELAY_MS' {
                    $trimmed = $val.Trim()
                    $parsed = 0
                    if (-not [int]::TryParse($trimmed, [ref]$parsed)) {
                        throw "sources.conf 來源 '$currentId' 的 MAX_DELAY_MS 必須為整數：$val"
                    }
                    $src.MaxDelayMs = $parsed
                }
                default {
                    throw "sources.conf 來源 '$currentId' 含有未知選項：$key"
                }
            }
            continue
        }

        # Top-level or source-block header: Name: value...
        if ($line -match '^([^:]+):\s*(.*)$') {
            $name = $Matches[1].Trim()
            $rest = $Matches[2].Trim()
            $nameUpper = $name.ToUpperInvariant()

            if ($nameUpper -eq 'ORDER') {
                $currentId = $null
                $orderSeen = $true
                [void]$order.Clear()
                foreach ($tok in ($rest -split '\s+')) {
                    if ([string]::IsNullOrEmpty($tok)) { continue }
                    [void]$order.Add($tok)
                }
                continue
            }

            if ($nameUpper -eq 'BACKFILL_FIELDS') {
                $currentId = $null
                $backfillSeen = $true
                [void]$backfillFields.Clear()
                foreach ($tok in ($rest -split '\s+')) {
                    if ([string]::IsNullOrEmpty($tok)) { continue }
                    [void]$backfillFields.Add($tok)
                }
                continue
            }

            # Source block header (value after colon should be empty)
            if (-not [string]::IsNullOrEmpty($rest)) {
                throw "sources.conf 來源區塊 '$name' 冒號後不應有值：$rest"
            }
            if ($sources.ContainsKey($name)) {
                throw "sources.conf 來源識別碼重複：$name"
            }
            $currentId = $name
            $sources[$name] = @{
                Id         = $name
                Name       = $name
                Type       = $null
                BaseUrl    = $null
                Vid        = $null
                MinDelayMs = $null
                MaxDelayMs = $null
            }
            continue
        }

        throw "sources.conf 無法解析的行：$line"
    }

    if (-not $orderSeen) {
        throw "sources.conf 缺少 ORDER"
    }
    if ($order.Count -eq 0) {
        throw "sources.conf 的 ORDER 不可為空"
    }

    # BACKFILL_FIELDS may be omitted or left empty → whole-record backup only
    if (-not $backfillSeen) {
        [void]$backfillFields.Clear()
    }

    foreach ($id in @($order)) {
        if (-not $sources.ContainsKey($id)) {
            throw "sources.conf 的 ORDER 含有未定義的來源：$id"
        }
    }

    foreach ($id in @($sources.Keys)) {
        $src = $sources[$id]
        if ([string]::IsNullOrWhiteSpace($src.Type)) {
            throw "sources.conf 來源 '$id' 缺少必要屬性 TYPE"
        }
        if ([string]::IsNullOrWhiteSpace($src.BaseUrl)) {
            throw "sources.conf 來源 '$id' 缺少必要屬性 BASE_URL"
        }
        # Normalize BASE_URL: strip trailing slash(es)
        $src.BaseUrl = $src.BaseUrl.TrimEnd('/')
    }

    if ($backfillFields.Count -gt 0) {
        $fieldDefs = ConvertFrom-FieldsConf -ConfPath $FieldsConfPath
        $knownNames = @{}
        foreach ($def in $fieldDefs) {
            $knownNames[$def.Name] = $true
        }
        foreach ($fieldName in @($backfillFields)) {
            if (-not $knownNames.ContainsKey($fieldName)) {
                throw "sources.conf 的 BACKFILL_FIELDS 含有 fields.conf 中不存在的欄位：$fieldName"
            }
        }
    }

    return @{
        Order          = @($order)
        BackfillFields = @($backfillFields)
        Sources        = $sources
    }
}
