#Requires -Version 3.0
# lib/sources/nbinet.ps1
# NBINet (Primo VE) source: search + sourceRecord, unified result shape.
# Depends on lib/http.ps1 (Invoke-GetWithRetry). Load http.ps1 before this file,
# or it will auto-dot-source a sibling ../http.ps1 when missing.

if (-not (Get-Command -Name Invoke-GetWithRetry -ErrorAction SilentlyContinue)) {
  $httpPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'http.ps1'
  if (Test-Path -LiteralPath $httpPath) {
    . $httpPath
  }
}

function Get-NbinetDefaultConfig {
  return @{
    Source   = 'nbinet'
    NAME     = 'NBINet 聯合目錄'
    TYPE     = 'primo'
    BASE_URL = 'https://nbinet.primo.exlibrisgroup.com'
    VID      = '886NCL_NBINET:NBINET'
  }
}

function New-NbinetSourceResult {
  param(
    [Parameter(Mandatory=$true)]
    [ValidateSet('Found','NotFound','Error')]
    [string]$Status,
    [string]$RecordId = $null,
    [string]$Title = $null,
    [string]$MarcText = $null,
    [string]$RawJson = $null,
    [string]$ErrorMessage = $null
  )
  return @{
    Status   = $Status
    Source   = 'nbinet'
    RecordId = $RecordId
    Title    = $Title
    MarcText = $MarcText
    RawJson  = $RawJson
    Error    = $ErrorMessage
  }
}

function Write-NbinetLog {
  param(
    [ValidateSet('INFO','WARN','ERROR')]
    [string]$Level,
    [string]$Message
  )
  if (Get-Command -Name Write-Log -ErrorAction SilentlyContinue) {
    Write-Log -Level $Level -Message $Message
  } else {
    Write-Host "[$Level] $Message"
  }
}

function Normalize-NbinetIsbnDigits {
  param([string]$Raw)
  if ([string]::IsNullOrWhiteSpace($Raw)) { return $null }
  return (($Raw -replace '[\s-]', '').Trim().ToUpper())
}

function Get-NbinetBaseUrl {
  param([hashtable]$Config)
  $cfg = if ($Config) { $Config } else { Get-NbinetDefaultConfig }
  $base = [string]$cfg['BASE_URL']
  if ([string]::IsNullOrWhiteSpace($base)) {
    $base = (Get-NbinetDefaultConfig)['BASE_URL']
  }
  return $base.TrimEnd('/')
}

function Get-NbinetVid {
  param([hashtable]$Config)
  $cfg = if ($Config) { $Config } else { Get-NbinetDefaultConfig }
  $vid = [string]$cfg['VID']
  if ([string]::IsNullOrWhiteSpace($vid)) {
    $vid = (Get-NbinetDefaultConfig)['VID']
  }
  return $vid
}

function Get-PrimoWarmupUrl {
  param([hashtable]$Config)
  $base = Get-NbinetBaseUrl -Config $Config
  $vid  = Get-NbinetVid -Config $Config
  return "$base/nde/home?vid=$vid&lang=zh-tw"
}

function Build-PrimoSearchUrl {
  param(
    [Parameter(Mandatory=$true)][string]$Isbn,
    [hashtable]$Config
  )
  $base = Get-NbinetBaseUrl -Config $Config
  $vid  = Get-NbinetVid -Config $Config
  $q = [uri]::EscapeDataString("any,contains,$Isbn")
  $vidEsc = [uri]::EscapeDataString($vid)
  return "$base/primaws/rest/pub/pnxs?q=$q&tab=LibraryCatalog&scope=MyInstitution&vid=$vidEsc&lang=zh-TW&offset=0&limit=10"
}

function Build-PrimoSourceRecordUrl {
  param(
    [Parameter(Mandatory=$true)][string]$DocId,
    [hashtable]$Config
  )
  $base = Get-NbinetBaseUrl -Config $Config
  $vid  = Get-NbinetVid -Config $Config
  $vidEsc = [uri]::EscapeDataString($vid)
  $docEsc = [uri]::EscapeDataString($DocId)
  return "$base/primaws/rest/pub/sourceRecord?docId=$docEsc&vid=$vidEsc"
}

function Get-PrimoSearchTotal {
  param([Parameter(Mandatory=$true)] $Response)
  try {
    $json = $Response.Content | ConvertFrom-Json
    if ($null -eq $json -or $null -eq $json.info) { return 0 }
    return [int]$json.info.total
  } catch {
    return 0
  }
}

function Test-PrimoNoResult {
  param([Parameter(Mandatory=$true)] $Response)
  try {
    $json = $Response.Content | ConvertFrom-Json
    if ($null -eq $json) { return $true }
    $total = 0
    if ($null -ne $json.info -and $null -ne $json.info.total) {
      $total = [int]$json.info.total
    }
    $docs = @()
    if ($null -ne $json.docs) { $docs = @($json.docs) }
    return ($total -le 0 -or $docs.Count -eq 0)
  } catch {
    return $true
  }
}

function Get-PrimoDocs {
  param([Parameter(Mandatory=$true)] $Response)
  try {
    $json = $Response.Content | ConvertFrom-Json
    if ($null -eq $json -or $null -eq $json.docs) { return @() }
    return @($json.docs)
  } catch {
    return @()
  }
}

function Get-PrimoDocRecordId {
  param([Parameter(Mandatory=$true)] $Doc)
  try {
    if ($null -eq $Doc.pnx -or $null -eq $Doc.pnx.control) { return $null }
    $ids = @($Doc.pnx.control.recordid)
    if ($ids.Count -eq 0 -or [string]::IsNullOrWhiteSpace([string]$ids[0])) { return $null }
    $rid = [string]$ids[0]
    if ($rid.StartsWith('alma')) { return $rid }
    return "alma$rid"
  } catch {
    return $null
  }
}

function Get-PrimoDocTitle {
  param([Parameter(Mandatory=$true)] $Doc)
  try {
    if ($null -eq $Doc.pnx -or $null -eq $Doc.pnx.display) { return $null }
    $titles = @($Doc.pnx.display.title)
    if ($titles.Count -eq 0) { return $null }
    return [string]$titles[0]
  } catch {
    return $null
  }
}

function Get-PrimoDocIsbnValues {
  param([Parameter(Mandatory=$true)] $Doc)
  $values = New-Object System.Collections.ArrayList
  try {
    if ($null -ne $Doc.pnx -and $null -ne $Doc.pnx.addata -and $null -ne $Doc.pnx.addata.isbn) {
      foreach ($v in @($Doc.pnx.addata.isbn)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$v)) {
          [void]$values.Add([string]$v)
        }
      }
    }
  } catch {}
  try {
    if ($null -ne $Doc.pnx -and $null -ne $Doc.pnx.addata -and $null -ne $Doc.pnx.addata.eisbn) {
      foreach ($v in @($Doc.pnx.addata.eisbn)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$v)) {
          [void]$values.Add([string]$v)
        }
      }
    }
  } catch {}
  try {
    if ($null -ne $Doc.pnx -and $null -ne $Doc.pnx.display -and $null -ne $Doc.pnx.display.identifier) {
      foreach ($v in @($Doc.pnx.display.identifier)) {
        $s = [string]$v
        if ([string]::IsNullOrWhiteSpace($s)) { continue }
        if ($s -match '(?i)\$\$CISBN\$\$V([0-9Xx\-]+)') {
          [void]$values.Add($Matches[1])
        } elseif ($s -match '(?i)ISBN[^0-9Xx]*([0-9Xx][0-9Xx\-]{8,})') {
          [void]$values.Add($Matches[1])
        } elseif ($s -match '([0-9]{13}|[0-9]{9}[0-9Xx])') {
          [void]$values.Add($Matches[1])
        }
      }
    }
  } catch {}
  return @($values)
}

function Test-PrimoDocIsbnMatch {
  param(
    [Parameter(Mandatory=$true)] $Doc,
    [Parameter(Mandatory=$true)] [string]$NormalizedIsbn
  )
  if ([string]::IsNullOrWhiteSpace($NormalizedIsbn)) { return $false }
  foreach ($raw in @(Get-PrimoDocIsbnValues -Doc $Doc)) {
    $n = Normalize-NbinetIsbnDigits -Raw $raw
    if ($n -and ($n -eq $NormalizedIsbn)) { return $true }
  }
  return $false
}

# Prefer docs whose ISBN matches (hyphens/spaces stripped). When none match,
# keep original order (first doc preferred) and set ExactMatch=$false.
function Get-PrimoOrderedDocs {
  param(
    [Parameter(Mandatory=$true)] $Response,
    [string]$Isbn = $null
  )
  $docs = @(Get-PrimoDocs -Response $Response)
  if ($docs.Count -eq 0) {
    return @{ Docs = @(); ExactMatch = $false }
  }

  $normalized = Normalize-NbinetIsbnDigits -Raw $Isbn
  if ([string]::IsNullOrWhiteSpace($normalized)) {
    return @{ Docs = $docs; ExactMatch = $false }
  }

  $matched = New-Object System.Collections.ArrayList
  foreach ($doc in $docs) {
    if (Test-PrimoDocIsbnMatch -Doc $doc -NormalizedIsbn $normalized) {
      [void]$matched.Add($doc)
    }
  }

  if ($matched.Count -gt 0) {
    return @{ Docs = @($matched); ExactMatch = $true }
  }
  return @{ Docs = $docs; ExactMatch = $false }
}

function Get-FirstPrimoRecordId {
  param(
    [Parameter(Mandatory=$true)] $Response,
    [string]$Isbn = $null
  )
  $ordered = Get-PrimoOrderedDocs -Response $Response -Isbn $Isbn
  $docs = @($ordered.Docs)
  if ($docs.Count -eq 0) { return $null }
  return Get-PrimoDocRecordId -Doc $docs[0]
}

function Get-FirstPrimoTitle {
  param(
    [Parameter(Mandatory=$true)] $Response,
    [string]$Isbn = $null
  )
  $ordered = Get-PrimoOrderedDocs -Response $Response -Isbn $Isbn
  $docs = @($ordered.Docs)
  if ($docs.Count -eq 0) { return $null }
  return Get-PrimoDocTitle -Doc $docs[0]
}

function ConvertTo-NbinetMarcText {
  param([string]$RawText)
  if ($null -eq $RawText) { return $null }
  return (($RawText -replace "`r`n|`n|`r", "`r`n").TrimEnd())
}

function Test-NbinetMarcFormat {
  param([string]$MarcText)
  if ([string]::IsNullOrWhiteSpace($MarcText)) { return $false }
  return ($MarcText -match '(?i)^leader\t')
}

function Invoke-NbinetSource {
  <#
    .SYNOPSIS
      Look up one ISBN on NBINet Primo and return a unified source result.
    .OUTPUTS
      Hashtable: Status (Found|NotFound|Error), Source, RecordId, Title,
      MarcText (TAG\t normalized), RawJson, Error
  #>
  param(
    [Parameter(Mandatory=$true)][string]$Isbn,
    [Parameter(Mandatory=$true)]$WebSession,
    [hashtable]$Config,
    [hashtable]$JsonHeaders,
    [hashtable]$TextHeaders,
    [string]$Referer = $null,
    [int]$MaxRetry = 3,
    [double]$InitialRetrySec = 3.0,
    [double]$RetryBackoff = 1.5,
    [int]$TimeoutSec = 30
  )

  if (-not $Config) { $Config = Get-NbinetDefaultConfig }
  if (-not $JsonHeaders) {
    $JsonHeaders = @{
      'User-Agent'      = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) PowerShellScraper/1.0'
      'Accept-Language' = 'zh-TW'
      'Accept'          = 'application/json, text/plain, */*'
    }
  }
  if (-not $TextHeaders) {
    $TextHeaders = @{
      'User-Agent'      = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) PowerShellScraper/1.0'
      'Accept-Language' = 'zh-TW'
      'Accept'          = 'text/plain, */*'
    }
  }
  if ([string]::IsNullOrWhiteSpace($Referer)) {
    $Referer = Get-PrimoWarmupUrl -Config $Config
  }

  $searchUrl = Build-PrimoSearchUrl -Isbn $Isbn -Config $Config
  $searchHeaders = @{}
  foreach ($k in $JsonHeaders.Keys) { $searchHeaders[$k] = $JsonHeaders[$k] }
  if (-not $searchHeaders.ContainsKey('Referer')) { $searchHeaders['Referer'] = $Referer }

  $searchResp = Invoke-GetWithRetry -Url $searchUrl -WebSession $WebSession -Headers $searchHeaders `
    -MaxRetry $MaxRetry -InitialDelaySec $InitialRetrySec -Backoff $RetryBackoff -TimeoutSec $TimeoutSec

  if (-not $searchResp) {
    return New-NbinetSourceResult -Status 'Error' -ErrorMessage "無法取得搜尋結果：$searchUrl"
  }

  $rawJson = [string]$searchResp.Content

  if (Test-PrimoNoResult -Response $searchResp) {
    return New-NbinetSourceResult -Status 'NotFound' -RawJson $rawJson
  }

  $ordered = Get-PrimoOrderedDocs -Response $searchResp -Isbn $Isbn
  $candidates = @($ordered.Docs)
  if ($candidates.Count -eq 0) {
    return New-NbinetSourceResult -Status 'NotFound' -RawJson $rawJson `
      -ErrorMessage '搜尋結果無法解析 docs'
  }

  if (-not $ordered.ExactMatch) {
    Write-NbinetLog -Level 'WARN' -Message "  NBINet：查無 ISBN 精確相符紀錄（ISBN=$Isbn），保留第一筆並依序嘗試。"
  }

  $lastError = $null
  foreach ($doc in $candidates) {
    $docId = Get-PrimoDocRecordId -Doc $doc
    $title = Get-PrimoDocTitle -Doc $doc
    if (-not $docId) {
      $lastError = '搜尋結果無法解析 recordid'
      continue
    }

    $marcUrl = Build-PrimoSourceRecordUrl -DocId $docId -Config $Config
    $marcHeaders = @{}
    foreach ($k in $TextHeaders.Keys) { $marcHeaders[$k] = $TextHeaders[$k] }
    if (-not $marcHeaders.ContainsKey('Referer')) { $marcHeaders['Referer'] = $searchUrl }

    $marcResp = Invoke-GetWithRetry -Url $marcUrl -WebSession $WebSession -Headers $marcHeaders `
      -MaxRetry $MaxRetry -InitialDelaySec $InitialRetrySec -Backoff $RetryBackoff -TimeoutSec $TimeoutSec

    if (-not $marcResp) {
      $lastError = "無法取得 MARC：$marcUrl"
      Write-NbinetLog -Level 'WARN' -Message "  NBINet：MARC 取得失敗，改試下一筆（$docId）。"
      continue
    }

    $marcText = ConvertTo-NbinetMarcText -RawText ([string]$marcResp.Content)
    if (-not (Test-NbinetMarcFormat -MarcText $marcText)) {
      $lastError = "MARC 內容空白或非預期格式（$docId）"
      Write-NbinetLog -Level 'WARN' -Message "  NBINet：MARC 格式不符，改試下一筆（$docId）。"
      continue
    }

    if (-not $ordered.ExactMatch) {
      Write-NbinetLog -Level 'WARN' -Message "  NBINet：採用非 ISBN 精確相符紀錄 $docId — $title"
    }

    return New-NbinetSourceResult -Status 'Found' -RecordId $docId -Title $title `
      -MarcText $marcText -RawJson $rawJson
  }

  if ([string]::IsNullOrWhiteSpace($lastError)) {
    $lastError = '所有候選紀錄皆無法取得有效 MARC'
  }
  return New-NbinetSourceResult -Status 'Error' -RawJson $rawJson -ErrorMessage $lastError
}
