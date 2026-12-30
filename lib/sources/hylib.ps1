#Requires -Version 3.0
# lib/sources/hylib.ps1
# Shared HyLib (Next.js + GraphQL) source for tpml / ksml / taichung.
# Depends on lib/http.ps1: Invoke-Get, Invoke-PostJson / Invoke-PostJsonWithRetry,
# and Invoke-WebRequestCompat with SkipHttpErrorCheck (HTTP status preserved for 403).
# Load http.ps1 before this file, or it will auto-dot-source ../http.ps1 when missing.

if (-not (Get-Command -Name Invoke-PostJson -ErrorAction SilentlyContinue)) {
  $httpPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'http.ps1'
  if (Test-Path -LiteralPath $httpPath) {
    . $httpPath
  }
}

function Write-HyLibLog {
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

function New-HyLibSourceResult {
  param(
    [Parameter(Mandatory=$true)]
    [ValidateSet('Found','NotFound','Error')]
    [string]$Status,
    [Parameter(Mandatory=$true)]
    [string]$Source,
    [string]$RecordId = $null,
    [string]$Title = $null,
    [string]$MarcText = $null,
    [string]$RawJson = $null,
    [string]$ErrorMessage = $null
  )
  return @{
    Status   = $Status
    Source   = $Source
    RecordId = $RecordId
    Title    = $Title
    MarcText = $MarcText
    RawJson  = $RawJson
    Error    = $ErrorMessage
  }
}

function Normalize-HyLibIsbnDigits {
  param([string]$Raw)
  if ([string]::IsNullOrWhiteSpace($Raw)) { return $null }
  return (($Raw -replace '[\s\-]', '').Trim().ToUpper())
}

function Get-HyLibConfigValue {
  param(
    [hashtable]$Config,
    [string]$Key,
    [string]$AltKey = $null
  )
  if (-not $Config) { return $null }
  if ($Config.ContainsKey($Key) -and $null -ne $Config[$Key] -and "$($Config[$Key])" -ne '') {
    return $Config[$Key]
  }
  if ($AltKey -and $Config.ContainsKey($AltKey) -and $null -ne $Config[$AltKey] -and "$($Config[$AltKey])" -ne '') {
    return $Config[$AltKey]
  }
  # Case-insensitive fallback for PS hashtables built from JSON / mixed keys
  foreach ($k in @($Config.Keys)) {
    if ([string]::Equals([string]$k, $Key, [StringComparison]::OrdinalIgnoreCase)) {
      return $Config[$k]
    }
    if ($AltKey -and [string]::Equals([string]$k, $AltKey, [StringComparison]::OrdinalIgnoreCase)) {
      return $Config[$k]
    }
  }
  return $null
}

function Get-HyLibSourceId {
  param([hashtable]$Config, [string]$Source = $null)
  if (-not [string]::IsNullOrWhiteSpace($Source)) { return $Source.Trim() }
  $id = Get-HyLibConfigValue -Config $Config -Key 'Id' -AltKey 'SOURCE'
  if ([string]::IsNullOrWhiteSpace([string]$id)) {
    $id = Get-HyLibConfigValue -Config $Config -Key 'Source'
  }
  if ([string]::IsNullOrWhiteSpace([string]$id)) {
    throw 'HyLib 來源缺少 Source / Id'
  }
  return ([string]$id).Trim()
}

function Get-HyLibBaseUrl {
  param([hashtable]$Config)
  $base = Get-HyLibConfigValue -Config $Config -Key 'BaseUrl' -AltKey 'BASE_URL'
  if ([string]::IsNullOrWhiteSpace([string]$base)) {
    throw 'HyLib 來源缺少 BASE_URL'
  }
  return ([string]$base).Trim().TrimEnd('/')
}

function New-HyLibSourceState {
  <#
    .SYNOPSIS
      Create a mutable HyLib session state (lazy warmup; not yet initialized).
  #>
  param(
    [Parameter(Mandatory=$true)][hashtable]$Config,
    [string]$Source = $null,
    [string]$UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) PowerShellScraper/1.0',
    [string]$AcceptLanguage = 'zh-TW',
    [int]$TimeoutSec = 30
  )

  $sourceId = Get-HyLibSourceId -Config $Config -Source $Source
  $baseUrl  = Get-HyLibBaseUrl -Config $Config

  return @{
    Source         = $sourceId
    Config         = $Config
    BaseUrl        = $baseUrl
    UserAgent      = $UserAgent
    AcceptLanguage = $AcceptLanguage
    TimeoutSec     = $TimeoutSec
    WebSession     = $null
    CsrfToken      = $null
    Initialized    = $false
  }
}

function Get-HyLibCsrfTokenFromHtml {
  param([string]$Html)
  if ([string]::IsNullOrWhiteSpace($Html)) { return $null }
  # Prefer __NEXT_DATA__ payload; fall back to first csrfToken JSON field.
  if ($Html -match '(?s)<script[^>]*\bid\s*=\s*["'']__NEXT_DATA__["''][^>]*>(.*?)</script>') {
    $chunk = $Matches[1]
    if ($chunk -match '"csrfToken"\s*:\s*"([^"]+)"') {
      return $Matches[1]
    }
  }
  if ($Html -match '"csrfToken"\s*:\s*"([^"]+)"') {
    return $Matches[1]
  }
  return $null
}

function Initialize-HyLibSource {
  <#
    .SYNOPSIS
      GET {BASE_URL}/ to obtain session cookies (HYSESSION; TPML may also set
      TS013f009f) and parse csrfToken from __NEXT_DATA__.
  #>
  param(
    [Parameter(Mandatory=$true)][hashtable]$State,
    [int]$TimeoutSec = 0
  )

  if (-not $State.ContainsKey('BaseUrl') -or [string]::IsNullOrWhiteSpace([string]$State.BaseUrl)) {
    throw 'Initialize-HyLibSource：State.BaseUrl 未設定'
  }

  $timeout = if ($TimeoutSec -gt 0) { $TimeoutSec } elseif ($State.TimeoutSec) { [int]$State.TimeoutSec } else { 30 }
  $baseUrl = ([string]$State.BaseUrl).TrimEnd('/')
  $warmupUrl = "$baseUrl/"

  $headers = @{
    'User-Agent'      = $(if ($State.UserAgent) { [string]$State.UserAgent } else { 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) PowerShellScraper/1.0' })
    'Accept-Language' = $(if ($State.AcceptLanguage) { [string]$State.AcceptLanguage } else { 'zh-TW' })
    'Accept'          = 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8'
  }

  $sess = New-Object Microsoft.PowerShell.Commands.WebRequestSession
  $resp = $null
  try {
    if (Get-Command -Name Invoke-Get -ErrorAction SilentlyContinue) {
      $resp = Invoke-Get -Url $warmupUrl -WebSession $sess -Headers $headers -TimeoutSec $timeout
    } else {
      $resp = Invoke-WebRequestCompat -Uri $warmupUrl -WebSession $sess -Headers $headers -TimeoutSec $timeout
    }
  } catch {
    throw "HyLib 預熱失敗（$baseUrl）：$($_.Exception.Message)"
  }

  if ($null -eq $resp) {
    throw "HyLib 預熱失敗（$baseUrl）：未收到回應"
  }

  $html = [string]$resp.Content
  $csrf = Get-HyLibCsrfTokenFromHtml -Html $html
  if ([string]::IsNullOrWhiteSpace($csrf)) {
    throw "HyLib 預熱失敗（$baseUrl）：無法從 __NEXT_DATA__ 解析 csrfToken"
  }

  $State.WebSession  = $sess
  $State.CsrfToken   = $csrf
  $State.BaseUrl     = $baseUrl
  $State.Initialized = $true
  $State.TimeoutSec  = $timeout
  return $State
}

function Ensure-HyLibSourceInitialized {
  param(
    [Parameter(Mandatory=$true)][hashtable]$State,
    [switch]$Force
  )
  if ($Force -or -not $State.Initialized -or $null -eq $State.WebSession -or [string]::IsNullOrWhiteSpace([string]$State.CsrfToken)) {
    [void](Initialize-HyLibSource -State $State)
  }
}

function New-HyLibGraphQlHeaders {
  param([Parameter(Mandatory=$true)][hashtable]$State)

  $baseUrl = ([string]$State.BaseUrl).TrimEnd('/')
  return @{
    'User-Agent'      = $(if ($State.UserAgent) { [string]$State.UserAgent } else { 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) PowerShellScraper/1.0' })
    'Accept-Language' = $(if ($State.AcceptLanguage) { [string]$State.AcceptLanguage } else { 'zh-TW' })
    'Accept'          = 'application/json, text/plain, */*'
    'X-CSRF-Token'    = [string]$State.CsrfToken
    'Origin'          = $baseUrl
    'Referer'         = "$baseUrl/"
  }
}

function ConvertTo-HyLibGraphQlJsonBody {
  param([Parameter(Mandatory=$true)][string]$Query)
  $payload = @{ query = $Query }
  return ($payload | ConvertTo-Json -Compress)
}

function Escape-HyLibGraphQlString {
  param([string]$Value)
  if ($null -eq $Value) { return '' }
  return (($Value -replace '\\', '\\\\') -replace '"', '\"')
}

function Get-HyLibResponseStatusCode {
  param($Response)
  if ($null -eq $Response) { return 0 }
  try { return [int]$Response.StatusCode } catch { return 0 }
}

function Invoke-HyLibGraphQl {
  param(
    [Parameter(Mandatory=$true)][hashtable]$State,
    [Parameter(Mandatory=$true)][string]$Query,
    [int]$MaxRetry = 3,
    [double]$InitialRetrySec = 3.0,
    [double]$RetryBackoff = 1.5,
    [int]$TimeoutSec = 0,
    [switch]$AllowRewarmOn403
  )

  Ensure-HyLibSourceInitialized -State $State

  $timeout = if ($TimeoutSec -gt 0) { $TimeoutSec } elseif ($State.TimeoutSec) { [int]$State.TimeoutSec } else { 30 }
  $url = "$($State.BaseUrl.TrimEnd('/'))/api/HyLibWS/graphql"
  $jsonBody = ConvertTo-HyLibGraphQlJsonBody -Query $Query
  $rewarmed = $false

  while ($true) {
    $headers = New-HyLibGraphQlHeaders -State $State
    $resp = $null

    if (Get-Command -Name Invoke-PostJsonWithRetry -ErrorAction SilentlyContinue) {
      $resp = Invoke-PostJsonWithRetry -Url $url -WebSession $State.WebSession -Headers $headers `
        -JsonBody $jsonBody -MaxRetry $MaxRetry -InitialDelaySec $InitialRetrySec `
        -Backoff $RetryBackoff -TimeoutSec $timeout
    } elseif (Get-Command -Name Invoke-PostJson -ErrorAction SilentlyContinue) {
      $resp = Invoke-PostJson -Url $url -WebSession $State.WebSession -Headers $headers `
        -JsonBody $jsonBody -TimeoutSec $timeout
    } else {
      throw '缺少 Invoke-PostJson / Invoke-PostJsonWithRetry（請先載入計畫中的 lib/http.ps1）'
    }

    $status = Get-HyLibResponseStatusCode -Response $resp
    if ($status -eq 403 -and $AllowRewarmOn403 -and -not $rewarmed) {
      Write-HyLibLog -Level 'WARN' -Message "  HyLib[$($State.Source)] 收到 HTTP 403，重新預熱 Session/CSRF 後重試一次。"
      Ensure-HyLibSourceInitialized -State $State -Force
      $rewarmed = $true
      continue
    }

    return @{
      Response   = $resp
      StatusCode = $status
      Url        = $url
      Body       = $jsonBody
    }
  }
}

function ConvertFrom-HyLibMarc {
  <#
    .SYNOPSIS
      Normalize HyLib MARC display text to TAG\t format for ConvertFrom-MarcText.
    .NOTES
      Control fields 001–009: ^(\d{3})    (.*)$ → TAG\tvalue (preserve 008 spaces).
      Data fields 010–999: ^(\d{3}) (.)(.) (.*)$ with blank indicators → #;
      subfield delimiter |x → " $x" then TrimStart so Parse-Subfields can strip
      " $2ncsclt" / " $4…" while keeping currency like NT$200.
  #>
  param([Parameter(Mandatory=$true)][string]$MarcText)

  if ([string]::IsNullOrWhiteSpace($MarcText)) { return $null }

  $linesOut = New-Object System.Collections.ArrayList

  foreach ($rawLine in ($MarcText -split "`r?`n")) {
    $line = $rawLine
    if ([string]::IsNullOrWhiteSpace($line)) { continue }

    # Already normalized
    if ($line -match '^\d{3}\t') {
      [void]$linesOut.Add($line)
      continue
    }
    if ($line -match '(?i)^leader\t') {
      [void]$linesOut.Add($line)
      continue
    }
    if ($line -match '(?i)^LEADER\s+(.*)$') {
      [void]$linesOut.Add(("leader`t" + $Matches[1].TrimEnd()))
      continue
    }

    if ($line -notmatch '^(\d{3})') { continue }
    $tag = $Matches[1]
    $tagNum = [int]$tag

    if ($tagNum -ge 1 -and $tagNum -le 9) {
      if ($line -match '^(\d{3})    (.*)$') {
        $val = $Matches[2]
        [void]$linesOut.Add(("{0}`t{1}" -f $tag, $val))
      }
      continue
    }

    if ($line -match '^(\d{3}) (.)(.) (.*)$') {
      $ind1 = $Matches[2]
      $ind2 = $Matches[3]
      $rest = $Matches[4]
      if ($ind1 -eq ' ') { $ind1 = '#' }
      if ($ind2 -eq ' ') { $ind2 = '#' }
      # |a → " $a"; then trim leading whitespace only
      $rest = [regex]::Replace($rest, '\|([a-z0-9])', ' $$$1')
      $rest = $rest.TrimStart()
      [void]$linesOut.Add(("{0}`t{1}{2}{3}" -f $tag, $ind1, $ind2, $rest))
    }
  }

  if ($linesOut.Count -eq 0) { return $null }
  return (($linesOut -join "`r`n") + "`r`n")
}

function Test-HyLibMarcText {
  param([string]$MarcText)
  if ([string]::IsNullOrWhiteSpace($MarcText)) { return $false }
  return [bool]($MarcText -match '(?m)^\d{3}\t')
}

function Test-HyLibIsbnTokenMatch {
  param(
    [string]$RawIsbnField,
    [Parameter(Mandatory=$true)][string]$NormalizedIsbn
  )
  if ([string]::IsNullOrWhiteSpace($RawIsbnField) -or [string]::IsNullOrWhiteSpace($NormalizedIsbn)) {
    return $false
  }
  # KSML may return "978… ； 978…"
  $parts = [regex]::Split([string]$RawIsbnField, '[;；,/\|]+|\s{2,}')
  foreach ($part in $parts) {
    $n = Normalize-HyLibIsbnDigits -Raw $part
    if ($n -and ($n -eq $NormalizedIsbn)) { return $true }
  }
  # Also accept when digits-only field contains the ISBN as a whole token
  $compact = Normalize-HyLibIsbnDigits -Raw $RawIsbnField
  if ($compact -and ($compact -eq $NormalizedIsbn)) { return $true }
  if ($compact -and $compact.Contains($NormalizedIsbn) -and ($NormalizedIsbn.Length -ge 10)) {
    return $true
  }
  return $false
}

function Get-HyLibRefMap {
  param($RefItems)
  $map = @{}
  if ($null -eq $RefItems) { return $map }
  foreach ($item in @($RefItems)) {
    try {
      $k = [string]$item.key
      if ([string]::IsNullOrWhiteSpace($k)) { continue }
      $map[$k] = [string]$item.value
    } catch {}
  }
  return $map
}

function Get-HyLibSearchCandidates {
  param(
    $SearchJson,
    [string]$NormalizedIsbn = $null
  )

  $candidates = New-Object System.Collections.ArrayList
  if ($null -eq $SearchJson -or $null -eq $SearchJson.data -or $null -eq $SearchJson.data.search) {
    return @{ Total = 0; Candidates = @(); ExactMatch = $false }
  }

  $search = $SearchJson.data.search
  $total = 0
  try {
    if ($null -ne $search.info -and $null -ne $search.info.total) {
      $total = [int]$search.info.total
    }
  } catch { $total = 0 }

  $values = @()
  try {
    if ($null -ne $search.list -and $null -ne $search.list.values) {
      $values = @($search.list.values)
    }
  } catch { $values = @() }

  foreach ($row in $values) {
    $refMap = Get-HyLibRefMap -RefItems $row.ref
    $sid = $null
    if ($refMap.ContainsKey('sid')) { $sid = [string]$refMap['sid'] }
    if ([string]::IsNullOrWhiteSpace($sid)) { continue }

    $isbnField = $null
    if ($refMap.ContainsKey('isbn')) { $isbnField = [string]$refMap['isbn'] }
    elseif ($refMap.ContainsKey('ISBN')) { $isbnField = [string]$refMap['ISBN'] }

    $title = $null
    if ($refMap.ContainsKey('title') -and -not [string]::IsNullOrWhiteSpace([string]$refMap['title'])) {
      $title = [string]$refMap['title']
    } elseif ($refMap.ContainsKey('tipn') -and -not [string]::IsNullOrWhiteSpace([string]$refMap['tipn'])) {
      $title = [string]$refMap['tipn']
    }

    $exact = $false
    if ($NormalizedIsbn) {
      $exact = Test-HyLibIsbnTokenMatch -RawIsbnField $isbnField -NormalizedIsbn $NormalizedIsbn
    }

    [void]$candidates.Add(@{
      Sid        = $sid.Trim()
      Title      = $title
      IsbnField  = $isbnField
      ExactMatch = $exact
      RefMap     = $refMap
    })
  }

  $exactList = @($candidates | Where-Object { $_.ExactMatch })
  $restList  = @($candidates | Where-Object { -not $_.ExactMatch })
  $ordered = @($exactList + $restList)
  $hasExact = ($exactList.Count -gt 0)

  return @{
    Total      = $total
    Candidates = $ordered
    ExactMatch = $hasExact
  }
}

function Get-HyLibDetailTitle {
  param($DetailJson, [string]$Fallback = $null)
  try {
    $values = $DetailJson.data.getBookDetail.values
    if ($null -ne $values) {
      foreach ($item in @($values)) {
        if ([string]$item.key -eq 'title' -and -not [string]::IsNullOrWhiteSpace([string]$item.value)) {
          return [string]$item.value
        }
      }
    }
  } catch {}
  return $Fallback
}

function Invoke-HyLibSource {
  <#
    .SYNOPSIS
      Look up one ISBN on a HyLib OPAC and return the unified source result.
      Performs lazy Initialize-HyLibSource on first use; on HTTP 403 re-warms once.
  #>
  param(
    [Parameter(Mandatory=$true)][string]$Isbn,
    [Parameter(Mandatory=$true)][hashtable]$State,
    [int]$MaxRetry = 3,
    [double]$InitialRetrySec = 3.0,
    [double]$RetryBackoff = 1.5,
    [int]$TimeoutSec = 0
  )

  $sourceId = [string]$State.Source
  if ([string]::IsNullOrWhiteSpace($sourceId)) { $sourceId = 'hylib' }

  $normalized = Normalize-HyLibIsbnDigits -Raw $Isbn
  if ([string]::IsNullOrWhiteSpace($normalized)) {
    return New-HyLibSourceResult -Status 'Error' -Source $sourceId -ErrorMessage "ISBN 無效：$Isbn"
  }

  $escaped = Escape-HyLibGraphQlString -Value $normalized
  $searchQuery = @"
query {
  search(Input: { searchField: ["ISBN"], searchInput: ["$escaped"], op: [], pageNo: 1, limit: 10 }) {
    info { total }
    list { values { ref { key value } } }
  }
}
"@

  try {
    Ensure-HyLibSourceInitialized -State $State
  } catch {
    return New-HyLibSourceResult -Status 'Error' -Source $sourceId -ErrorMessage $_.Exception.Message
  }

  $searchWrap = $null
  try {
    $searchWrap = Invoke-HyLibGraphQl -State $State -Query $searchQuery `
      -MaxRetry $MaxRetry -InitialRetrySec $InitialRetrySec -RetryBackoff $RetryBackoff `
      -TimeoutSec $TimeoutSec -AllowRewarmOn403
  } catch {
    return New-HyLibSourceResult -Status 'Error' -Source $sourceId -ErrorMessage "HyLib 搜尋失敗：$($_.Exception.Message)"
  }

  $searchResp = $searchWrap.Response
  if ($null -eq $searchResp) {
    return New-HyLibSourceResult -Status 'Error' -Source $sourceId -ErrorMessage "HyLib 搜尋失敗：未收到回應（$($searchWrap.Url)）"
  }

  $status = [int]$searchWrap.StatusCode
  $rawSearch = [string]$searchResp.Content
  if ($status -eq 403) {
    return New-HyLibSourceResult -Status 'Error' -Source $sourceId -RawJson $rawSearch `
      -ErrorMessage 'HyLib 搜尋失敗：HTTP 403（重新預熱後仍被拒絕）'
  }
  if ($status -lt 200 -or $status -ge 300) {
    return New-HyLibSourceResult -Status 'Error' -Source $sourceId -RawJson $rawSearch `
      -ErrorMessage "HyLib 搜尋失敗：HTTP $status"
  }

  $searchJson = $null
  try {
    $searchJson = $rawSearch | ConvertFrom-Json
  } catch {
    return New-HyLibSourceResult -Status 'Error' -Source $sourceId -RawJson $rawSearch `
      -ErrorMessage "HyLib 搜尋回應不是有效 JSON：$($_.Exception.Message)"
  }

  # StrictMode-safe: ConvertFrom-Json objects omit missing properties
  if ($null -ne $searchJson.PSObject.Properties['errors'] -and $null -ne $searchJson.errors) {
    $errMsg = 'HyLib GraphQL search errors'
    try {
      $msgs = @($searchJson.errors | ForEach-Object { [string]$_.message } | Where-Object { $_ })
      if ($msgs.Count -gt 0) { $errMsg = ($msgs -join '; ') }
    } catch {}
    return New-HyLibSourceResult -Status 'Error' -Source $sourceId -RawJson $rawSearch -ErrorMessage $errMsg
  }

  $parsed = Get-HyLibSearchCandidates -SearchJson $searchJson -NormalizedIsbn $normalized
  if ($parsed.Total -le 0) {
    return New-HyLibSourceResult -Status 'NotFound' -Source $sourceId -RawJson $rawSearch
  }

  $candidates = @($parsed.Candidates)
  if ($candidates.Count -eq 0) {
    return New-HyLibSourceResult -Status 'NotFound' -Source $sourceId -RawJson $rawSearch `
      -ErrorMessage '搜尋 total>0 但無法解析 sid'
  }

  if (-not $parsed.ExactMatch) {
    Write-HyLibLog -Level 'WARN' -Message "  HyLib[$sourceId]：搜尋結果無 ISBN 精確相符欄位（ISBN=$normalized），依序嘗試 sid。"
  }

  $lastError = $null
  $lastRaw = $rawSearch

  foreach ($cand in $candidates) {
    $sid = [string]$cand.Sid
    $sidEsc = Escape-HyLibGraphQlString -Value $sid
    # GraphQL id is Int; keep numeric sids unquoted.
    $idLiteral = $sid
    if ($sid -notmatch '^\d+$') {
      $idLiteral = "`"$sidEsc`""
    }

    $detailQuery = @"
query {
  getBookDetail(id: $idLiteral) {
    marc
    values { key value }
  }
}
"@

    $detailWrap = $null
    try {
      $detailWrap = Invoke-HyLibGraphQl -State $State -Query $detailQuery `
        -MaxRetry $MaxRetry -InitialRetrySec $InitialRetrySec -RetryBackoff $RetryBackoff `
        -TimeoutSec $TimeoutSec -AllowRewarmOn403
    } catch {
      $lastError = "getBookDetail($sid) 失敗：$($_.Exception.Message)"
      continue
    }

    $detailResp = $detailWrap.Response
    if ($null -eq $detailResp) {
      $lastError = "getBookDetail($sid) 未收到回應"
      continue
    }

    $dStatus = [int]$detailWrap.StatusCode
    $rawDetail = [string]$detailResp.Content
    $lastRaw = $rawDetail

    if ($dStatus -eq 403) {
      $lastError = "getBookDetail($sid) HTTP 403（重新預熱後仍被拒絕）"
      continue
    }
    if ($dStatus -lt 200 -or $dStatus -ge 300) {
      $lastError = "getBookDetail($sid) HTTP $dStatus"
      continue
    }

    $detailJson = $null
    try {
      $detailJson = $rawDetail | ConvertFrom-Json
    } catch {
      $lastError = "getBookDetail($sid) JSON 解析失敗：$($_.Exception.Message)"
      continue
    }

    if ($null -ne $detailJson.PSObject.Properties['errors'] -and $null -ne $detailJson.errors) {
      $errMsg = "getBookDetail($sid) GraphQL errors"
      try {
        $msgs = @($detailJson.errors | ForEach-Object { [string]$_.message } | Where-Object { $_ })
        if ($msgs.Count -gt 0) { $errMsg = ($msgs -join '; ') }
      } catch {}
      $lastError = $errMsg
      continue
    }

    $rawMarc = $null
    try {
      $rawMarc = [string]$detailJson.data.getBookDetail.marc
    } catch {
      $lastError = "getBookDetail($sid) 缺少 marc"
      continue
    }

    if ([string]::IsNullOrWhiteSpace($rawMarc)) {
      $lastError = "getBookDetail($sid) marc 空白"
      continue
    }

    $marcText = ConvertFrom-HyLibMarc -MarcText $rawMarc
    if (-not (Test-HyLibMarcText -MarcText $marcText)) {
      $lastError = "getBookDetail($sid) MARC 正規化後無效"
      continue
    }

    $title = Get-HyLibDetailTitle -DetailJson $detailJson -Fallback $cand.Title
    return New-HyLibSourceResult -Status 'Found' -Source $sourceId `
      -RecordId $sid -Title $title -MarcText $marcText -RawJson $rawDetail
  }

  $msg = if ($lastError) { $lastError } else { '所有候選 sid 皆無法取得有效 MARC' }
  return New-HyLibSourceResult -Status 'Error' -Source $sourceId -RawJson $lastRaw -ErrorMessage $msg
}
