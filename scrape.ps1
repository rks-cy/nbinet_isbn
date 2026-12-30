param(
  [string]$InputFile      = ".\isbn.csv",
  [string]$OutputDir      = ".\grabbed_isbn",
  [string]$SourcesConf    = ".\sources.conf",
  [string]$FieldsConf     = ".\fields.conf",
  [string]$ReportCsv      = ".\source_report.csv",
  [string]$UserAgent      = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) PowerShellScraper/1.0",
  [string]$AcceptLanguage = "zh-TW",
  [hashtable]$ExtraHeaders = @{},
  [int]$MinDelayMs = 500,
  [int]$MaxDelayMs = 900,
  [int]$MaxRetry = 3,
  [double]$InitialRetrySec = 3.0,
  [double]$RetryBackoff = 1.5,
  [int]$TimeoutSec = 30,
  [switch]$AppendLog = $false,
  [switch]$Interactive = $false
)
Write-Host "[SCRAPE] script started"

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
$ProgressPreference = 'SilentlyContinue'

$scriptDir = $PSScriptRoot
$logPath   = Join-Path $scriptDir 'scrape.log'
if (-not $AppendLog) { "" | Out-File -FilePath $logPath -Encoding utf8 }
function Write-Log {
  param(
    [ValidateSet('INFO','WARN','ERROR')] [string]$Level,
    [string]$Message
  )
  $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
  $line = "[$ts] [$Level] $Message"
  Write-Host $line
  Add-Content -Path $logPath -Value $line -Encoding utf8
}
Write-Log -Level 'INFO' -Message "Scrape.ps1 啟動，PSScriptRoot=$scriptDir"

function Resolve-ScriptPath {
  param([string]$Path)
  $Path = $Path.Trim('"').Trim()
  if ([System.IO.Path]::IsPathRooted($Path)) { return $Path }
  return [System.IO.Path]::GetFullPath((Join-Path $scriptDir $Path))
}

function Format-CsvCell {
  param([string]$Value)
  if ($null -eq $Value) { $Value = '' }
  if ($Value -match '[",\r\n]') {
    return '"' + $Value.Replace('"', '""') + '"'
  }
  return $Value
}

function Normalize-Isbn {
  param([string]$Raw)
  if ([string]::IsNullOrWhiteSpace($Raw)) { return $null }
  $s = ($Raw -replace '[\s-]', '').Trim().ToUpper()
  if ($s -match '^\d{13}$') { return $s }
  if ($s -match '^\d{9}[\dX]$') { return $s }
  return $null
}

function New-JsonHeaders {
  param([string]$Ref = $null)
  $h = @{
    'User-Agent'      = $UserAgent
    'Accept-Language' = $AcceptLanguage
    'Accept'          = 'application/json, text/plain, */*'
  }
  if ($Ref) { $h['Referer'] = $Ref }
  if ($ExtraHeaders) { foreach ($k in $ExtraHeaders.Keys) { $h[$k] = $ExtraHeaders[$k] } }
  return $h
}

function New-TextHeaders {
  param([string]$Ref = $null)
  $h = @{
    'User-Agent'      = $UserAgent
    'Accept-Language' = $AcceptLanguage
    'Accept'          = 'text/plain, */*'
  }
  if ($Ref) { $h['Referer'] = $Ref }
  if ($ExtraHeaders) { foreach ($k in $ExtraHeaders.Keys) { $h[$k] = $ExtraHeaders[$k] } }
  return $h
}

function Get-SourceDelayBounds {
  param(
    [hashtable]$SourceCfg,
    [int]$DefaultMin,
    [int]$DefaultMax
  )
  $min = $DefaultMin
  $max = $DefaultMax
  if ($null -ne $SourceCfg -and $null -ne $SourceCfg.MinDelayMs) { $min = [int]$SourceCfg.MinDelayMs }
  if ($null -ne $SourceCfg -and $null -ne $SourceCfg.MaxDelayMs) { $max = [int]$SourceCfg.MaxDelayMs }
  if ($max -lt $min) { $max = $min }
  return @{ Min = $min; Max = $max }
}

function Clear-IsbnOutputFiles {
  param(
    [Parameter(Mandatory=$true)][string]$Dir,
    [Parameter(Mandatory=$true)][string]$Isbn
  )
  $removed = 0
  Get-ChildItem -LiteralPath $Dir -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -like ($Isbn + '.*') -or $_.Name -eq ($Isbn + '.txt') } |
    ForEach-Object {
      Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
      $removed++
    }
  return $removed
}

function Save-SourceArtifacts {
  param(
    [Parameter(Mandatory=$true)][string]$Dir,
    [Parameter(Mandatory=$true)][string]$Isbn,
    [Parameter(Mandatory=$true)][string]$SourceId,
    [string]$MarcText,
    [string]$RawJson
  )
  $txtPath  = Join-Path $Dir ("{0}.{1}.txt" -f $Isbn, $SourceId)
  $jsonPath = Join-Path $Dir ("{0}.{1}.json" -f $Isbn, $SourceId)

  $norm = ''
  if (-not [string]::IsNullOrWhiteSpace($MarcText)) {
    $norm = ($MarcText -replace "`r`n|`n|`r", "`r`n").TrimEnd()
  }
  $norm | Out-File -FilePath $txtPath -Encoding utf8

  if ($null -eq $RawJson) { $RawJson = '' }
  $RawJson | Out-File -FilePath $jsonPath -Encoding utf8

  return @{ TxtPath = $txtPath; JsonPath = $jsonPath }
}

function Get-FieldValueFromMarc {
  param(
    [Parameter(Mandatory=$true)][string]$MarcText,
    [Parameter(Mandatory=$true)][hashtable]$FieldDef
  )
  if ([string]::IsNullOrWhiteSpace($MarcText)) { return '' }
  $records = ConvertFrom-MarcText -RawText $MarcText
  $warnList = [System.Collections.ArrayList]::new()
  return [string](Get-FieldValue -Records $records -FieldDef $FieldDef -WarnList ([ref]$warnList))
}

function Get-PresentBackfillFields {
  param(
    [Parameter(Mandatory=$true)][string]$MarcText,
    [Parameter(Mandatory=$true)][AllowEmptyCollection()][string[]]$FieldNames,
    [Parameter(Mandatory=$true)][hashtable]$FieldDefsByName
  )
  $present = [System.Collections.ArrayList]::new()
  foreach ($name in @($FieldNames)) {
    if (-not $FieldDefsByName.ContainsKey($name)) { continue }
    $val = Get-FieldValueFromMarc -MarcText $MarcText -FieldDef $FieldDefsByName[$name]
    if (-not [string]::IsNullOrWhiteSpace($val)) {
      [void]$present.Add($name)
    }
  }
  [string[]]$out = @($present.ToArray())
  return $out
}

function Get-MissingBackfillFields {
  param(
    [Parameter(Mandatory=$true)][System.Collections.IDictionary]$FilledMap,
    [Parameter(Mandatory=$true)][AllowEmptyCollection()][string[]]$FieldNames
  )
  $missing = [System.Collections.ArrayList]::new()
  foreach ($name in @($FieldNames)) {
    if (-not $FilledMap.ContainsKey($name)) {
      [void]$missing.Add($name)
    }
  }
  [string[]]$out = @($missing.ToArray())
  return $out
}

# ---------------------------------------------------------------------------
# Resolve paths & load libraries
# ---------------------------------------------------------------------------
try {
  $inputPath = Resolve-Path -Path (Resolve-ScriptPath $InputFile) -ErrorAction Stop
} catch {
  Write-Log -Level 'ERROR' -Message "無法解析輸入檔路徑：$InputFile ；錯誤：$($_.Exception.Message)"
  exit 1
}

$resolvedOutputDir   = Resolve-ScriptPath $OutputDir
$resolvedSourcesConf = Resolve-ScriptPath $SourcesConf
$resolvedFieldsConf  = Resolve-ScriptPath $FieldsConf
$resolvedReportCsv   = Resolve-ScriptPath $ReportCsv

New-Item -ItemType Directory -Force -Path $resolvedOutputDir | Out-Null
Write-Log -Level 'INFO' -Message "輸出目錄：$resolvedOutputDir"

$libDir = Join-Path $scriptDir 'lib'
. (Join-Path $libDir 'http.ps1')
. (Join-Path $libDir 'marc_parse.ps1')
. (Join-Path $libDir 'sources_conf.ps1')
. (Join-Path $libDir 'sources/nbinet.ps1')
. (Join-Path $libDir 'sources/hylib.ps1')

try {
  $sourcesConfig = ConvertFrom-SourcesConf -ConfPath $resolvedSourcesConf -FieldsConfPath $resolvedFieldsConf
} catch {
  Write-Log -Level 'ERROR' -Message "sources.conf 載入失敗：$($_.Exception.Message)"
  exit 1
}

try {
  $allFieldDefs = ConvertFrom-FieldsConf -ConfPath $resolvedFieldsConf
} catch {
  Write-Log -Level 'ERROR' -Message "fields.conf 載入失敗：$($_.Exception.Message)"
  exit 1
}

$fieldDefsByName = @{}
foreach ($def in $allFieldDefs) {
  $fieldDefsByName[$def.Name] = $def
}

$order = @($sourcesConfig.Order)
$backfillFields = @($sourcesConfig.BackfillFields)
$sourcesMap = $sourcesConfig.Sources

Write-Log -Level 'INFO' -Message ("查詢順序：{0}" -f ($order -join ' → '))
if ($backfillFields.Count -eq 0) {
  Write-Log -Level 'INFO' -Message 'BACKFILL_FIELDS 為空：僅在整筆查無時備援。'
} else {
  Write-Log -Level 'INFO' -Message ("缺欄補查欄位：{0}" -f ($backfillFields -join '、'))
}

# ---------------------------------------------------------------------------
# Prepare per-source runtime state (nbinet session / HyLib lazy states)
# ---------------------------------------------------------------------------
$nbinetSession = $null
$nbinetReferer = $null
$hylibStates = @{}

foreach ($sourceId in $order) {
  $cfg = $sourcesMap[$sourceId]
  $type = ([string]$cfg.Type).Trim().ToLowerInvariant()
  if ($type -eq 'primo') {
    if ($null -eq $nbinetSession) {
      $nbinetReferer = Get-PrimoWarmupUrl -Config $cfg
      Write-Log -Level 'INFO' -Message "預熱 NBINet Session：$nbinetReferer"
      $nbinetSession = Initialize-WebSession -WarmupUrl $nbinetReferer -Headers (New-JsonHeaders) -TimeoutSec $TimeoutSec
    }
  } elseif ($type -eq 'hylib') {
    $hylibStates[$sourceId] = New-HyLibSourceState -Config $cfg -Source $sourceId `
      -UserAgent $UserAgent -AcceptLanguage $AcceptLanguage -TimeoutSec $TimeoutSec
  } else {
    Write-Log -Level 'WARN' -Message "來源 '$sourceId' 的 TYPE='$($cfg.Type)' 未知，查詢時將記為錯誤。"
  }
}

# ---------------------------------------------------------------------------
# Read ISBN list
# ---------------------------------------------------------------------------
$lines = Get-Content -Path $inputPath -Encoding UTF8
$isbnRows = [System.Collections.ArrayList]::new()
foreach ($raw in $lines) {
  if ([string]::IsNullOrWhiteSpace($raw)) { continue }
  $trimmed = $raw.Trim()
  if ($trimmed -match '^(?i)登錄號\s*,') { continue }
  $parts = $trimmed.Split(',', 2)
  if ($parts.Count -lt 2) {
    Write-Log -Level 'WARN' -Message "略過格式不符的列：$trimmed"
    continue
  }
  $regNo = $parts[0].Trim()
  $isbn  = Normalize-Isbn $parts[1]
  if (-not $isbn) {
    Write-Log -Level 'WARN' -Message "登錄號=$regNo：ISBN '$($parts[1])' 非 10/13 碼，跳過。"
    continue
  }
  [void]$isbnRows.Add(@{ RegisterNumber = $regNo; Isbn = $isbn })
}

if ($isbnRows.Count -eq 0) {
  Write-Log -Level 'ERROR' -Message "輸入檔沒有任何有效 ISBN：$inputPath"
  exit 1
}

Write-Log -Level 'INFO' -Message "逾時設定：每次請求最多等待 $TimeoutSec 秒，失敗後最多重試 $MaxRetry 次"
Write-Log -Level 'INFO' -Message "總計 $($isbnRows.Count) 筆 ISBN，開始處理。"

$reportRows = [System.Collections.ArrayList]::new()
[void]$reportRows.Add(('登錄號','ISBN','狀態','主要來源','補查來源','已補欄位','仍缺核心欄位','備註' | ForEach-Object { Format-CsvCell $_ }) -join ',')

# ---------------------------------------------------------------------------
# Process each ISBN
# ---------------------------------------------------------------------------
$idx = 0
foreach ($row in $isbnRows) {
  $idx++
  $regNo = [string]$row.RegisterNumber
  $isbn  = [string]$row.Isbn
  Write-Log -Level 'INFO' -Message "第 $idx 筆：處理 登錄號=$regNo ISBN=$isbn"

  $cleared = Clear-IsbnOutputFiles -Dir $resolvedOutputDir -Isbn $isbn
  if ($cleared -gt 0) {
    Write-Log -Level 'INFO' -Message "  已清除舊暫存檔 $cleared 個（$isbn.*）"
  }

  $primarySource = $null
  $backupSources = [System.Collections.ArrayList]::new()
  $filledFields  = @{}          # fieldName -> sourceId that first provided it
  $notes         = [System.Collections.ArrayList]::new()
  $anyFound      = $false
  $anyError      = $false

  foreach ($sourceId in $order) {
    # Early stop: already have a primary record and no remaining core gaps
    # (when BACKFILL_FIELDS empty, stop after first Found — whole-record backup only)
    if ($anyFound) {
      if ($backfillFields.Count -eq 0) {
        Write-Log -Level 'INFO' -Message "  BACKFILL_FIELDS 為空且已有主要來源，停止後續查詢。"
        break
      }
      $stillMissing = @(Get-MissingBackfillFields -FilledMap $filledFields -FieldNames $backfillFields)
      if ($stillMissing.Count -eq 0) {
        Write-Log -Level 'INFO' -Message "  核心欄位已齊全，提早終止後續來源。"
        break
      }
    }

    $cfg = $sourcesMap[$sourceId]
    $type = ([string]$cfg.Type).Trim().ToLowerInvariant()
    $bounds = Get-SourceDelayBounds -SourceCfg $cfg -DefaultMin $MinDelayMs -DefaultMax $MaxDelayMs
    Start-Sleep -Milliseconds (Get-Random -Minimum $bounds.Min -Maximum ($bounds.Max + 1))

    Write-Log -Level 'INFO' -Message "  查詢來源：$sourceId（TYPE=$type）"
    $result = $null

    try {
      if ($type -eq 'primo') {
        if ($null -eq $nbinetSession) {
          $nbinetReferer = Get-PrimoWarmupUrl -Config $cfg
          $nbinetSession = Initialize-WebSession -WarmupUrl $nbinetReferer -Headers (New-JsonHeaders) -TimeoutSec $TimeoutSec
        }
        $result = Invoke-NbinetSource -Isbn $isbn -WebSession $nbinetSession -Config $cfg `
          -JsonHeaders (New-JsonHeaders -Ref $nbinetReferer) `
          -TextHeaders (New-TextHeaders -Ref $nbinetReferer) `
          -Referer $nbinetReferer `
          -MaxRetry $MaxRetry -InitialRetrySec $InitialRetrySec -RetryBackoff $RetryBackoff `
          -TimeoutSec $TimeoutSec
      } elseif ($type -eq 'hylib') {
        if (-not $hylibStates.ContainsKey($sourceId)) {
          $hylibStates[$sourceId] = New-HyLibSourceState -Config $cfg -Source $sourceId `
            -UserAgent $UserAgent -AcceptLanguage $AcceptLanguage -TimeoutSec $TimeoutSec
        }
        $result = Invoke-HyLibSource -Isbn $isbn -State $hylibStates[$sourceId] `
          -MaxRetry $MaxRetry -InitialRetrySec $InitialRetrySec -RetryBackoff $RetryBackoff `
          -TimeoutSec $TimeoutSec
      } else {
        $result = @{
          Status   = 'Error'
          Source   = $sourceId
          RecordId = $null
          Title    = $null
          MarcText = $null
          RawJson  = $null
          Error    = "未知的來源 TYPE：$($cfg.Type)"
        }
      }
    } catch {
      $result = @{
        Status   = 'Error'
        Source   = $sourceId
        RecordId = $null
        Title    = $null
        MarcText = $null
        RawJson  = $null
        Error    = $_.Exception.Message
      }
    }

    $status = [string]$result.Status
    if ($status -eq 'Found') {
      $anyFound = $true
      $saved = Save-SourceArtifacts -Dir $resolvedOutputDir -Isbn $isbn -SourceId $sourceId `
        -MarcText ([string]$result.MarcText) -RawJson ([string]$result.RawJson)
      $titlePart = if ($result.Title) { " — $($result.Title)" } else { '' }
      Write-Log -Level 'INFO' -Message "  $sourceId：Found recordId=$($result.RecordId)$titlePart → $(Split-Path -Leaf $saved.TxtPath)"

      if ($null -eq $primarySource) {
        $primarySource = $sourceId
        if ($backfillFields.Count -gt 0) {
          $present = @(Get-PresentBackfillFields -MarcText ([string]$result.MarcText) `
            -FieldNames $backfillFields -FieldDefsByName $fieldDefsByName)
          foreach ($fname in $present) {
            $filledFields[$fname] = $sourceId
          }
          $miss = @(Get-MissingBackfillFields -FilledMap $filledFields -FieldNames $backfillFields)
          if ($miss.Count -eq 0) {
            Write-Log -Level 'INFO' -Message "  $sourceId：核心欄位齊全。"
          } else {
            Write-Log -Level 'INFO' -Message ("  $sourceId：仍缺核心欄位：{0}" -f ($miss -join '、'))
          }
        }
      } else {
        [void]$backupSources.Add($sourceId)
        if ($backfillFields.Count -gt 0) {
          $beforeMissing = @(Get-MissingBackfillFields -FilledMap $filledFields -FieldNames $backfillFields)
          $present = @(Get-PresentBackfillFields -MarcText ([string]$result.MarcText) `
            -FieldNames $beforeMissing -FieldDefsByName $fieldDefsByName)
          foreach ($fname in $present) {
            if (-not $filledFields.ContainsKey($fname)) {
              $filledFields[$fname] = $sourceId
              Write-Log -Level 'INFO' -Message "  $sourceId：補齊欄位「$fname」"
            }
          }
          $miss = @(Get-MissingBackfillFields -FilledMap $filledFields -FieldNames $backfillFields)
          if ($miss.Count -eq 0) {
            Write-Log -Level 'INFO' -Message "  $sourceId：補查後核心欄位已齊全，將提早終止。"
          } else {
            Write-Log -Level 'INFO' -Message ("  $sourceId：補查後仍缺：{0}" -f ($miss -join '、'))
          }
        }
      }
    } elseif ($status -eq 'NotFound') {
      Write-Log -Level 'INFO' -Message "  $sourceId：NotFound"
      [void]$notes.Add("${sourceId}=查無")
    } else {
      $anyError = $true
      $errMsg = if ($result.Error) { [string]$result.Error } else { '未知錯誤' }
      Write-Log -Level 'ERROR' -Message "  $sourceId：Error — $errMsg"
      [void]$notes.Add("${sourceId}=錯誤:$errMsg")
    }
  }

  # Build report row
  $finalMissing = @()
  $filledByBackup = [System.Collections.ArrayList]::new()
  if ($anyFound -and $backfillFields.Count -gt 0) {
    $finalMissing = @(Get-MissingBackfillFields -FilledMap $filledFields -FieldNames $backfillFields)
    foreach ($fname in $backfillFields) {
      if ($filledFields.ContainsKey($fname) -and $null -ne $primarySource -and $filledFields[$fname] -ne $primarySource) {
        [void]$filledByBackup.Add($fname)
      }
    }
  }

  if (-not $anyFound) {
    $rowStatus = if ($anyError) { '失敗' } else { '查無' }
  } elseif ($backfillFields.Count -eq 0 -or $finalMissing.Count -eq 0) {
    $rowStatus = '齊全'
  } else {
    $rowStatus = '缺欄'
  }

  $backupJoined = ($backupSources -join ';')
  $filledJoined = ($filledByBackup -join ';')
  $missingJoined = ($finalMissing -join ';')
  $notesJoined = ($notes -join ';')

  $reportLine = @(
    (Format-CsvCell $regNo),
    (Format-CsvCell $isbn),
    (Format-CsvCell $rowStatus),
    (Format-CsvCell $(if ($primarySource) { $primarySource } else { '' })),
    (Format-CsvCell $backupJoined),
    (Format-CsvCell $filledJoined),
    (Format-CsvCell $missingJoined),
    (Format-CsvCell $notesJoined)
  ) -join ','
  [void]$reportRows.Add($reportLine)

  Write-Log -Level 'INFO' -Message "  結果：狀態=$rowStatus 主要來源=$primarySource 補查來源=$backupJoined"

  if ($Interactive -and -not $anyFound) {
    Write-Host "[無結果] 登錄號=$regNo ISBN=$isbn  按空白鍵繼續..." -ForegroundColor Yellow
    while ($true) {
      $key = [Console]::ReadKey($true)
      if ($key.Key -eq 'Spacebar') { break }
    }
  }
}

# ---------------------------------------------------------------------------
# Write source_report.csv (UTF-8 BOM)
# ---------------------------------------------------------------------------
$csvContent = ($reportRows -join "`r`n") + "`r`n"
[System.IO.File]::WriteAllText($resolvedReportCsv, $csvContent, [System.Text.UTF8Encoding]::new($true))
Write-Log -Level 'INFO' -Message "source_report.csv 已寫入：$resolvedReportCsv（$($isbnRows.Count) 筆）"
Write-Log -Level 'INFO' -Message "全部處理完成。"
