#Requires -Version 3.0

function ConvertFrom-WebExceptionResponse {
  <#
  .SYNOPSIS
    Build a response-like object from a WebException so callers can read StatusCode
    (e.g. 403) on Windows PowerShell 5.1, where Invoke-WebRequest throws on HTTP errors.
  #>
  param(
    [Parameter(Mandatory=$true)] $ErrorRecord
  )

  $ex = $ErrorRecord.Exception
  $response = $null

  while ($null -ne $ex) {
    if ($ex -is [System.Net.WebException] -and $null -ne $ex.Response) {
      $response = $ex.Response
      break
    }
    if ($ex.PSObject.Properties['Response'] -and $null -ne $ex.Response) {
      $response = $ex.Response
      break
    }
    $ex = $ex.InnerException
  }

  if ($null -eq $response) { return $null }

  $statusCode = 0
  try { $statusCode = [int]$response.StatusCode } catch {
    try { $statusCode = [int][System.Net.HttpStatusCode]$response.StatusCode } catch { $statusCode = 0 }
  }

  $content = ''
  try {
    $stream = $response.GetResponseStream()
    if ($null -ne $stream) {
      $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
      try { $content = $reader.ReadToEnd() } finally { $reader.Dispose() }
    }
  } catch {
    $content = ''
  }

  return [pscustomobject]@{
    StatusCode = $statusCode
    Content    = $content
    Headers    = $response.Headers
    RawContent = $content
  }
}

function Invoke-WebRequestCompat {
  param(
    [Parameter(Mandatory=$true)] [string]$Uri,
    [Parameter(Mandatory=$true)] $WebSession,
    [Parameter(Mandatory=$true)] [hashtable]$Headers,
    [int]$TimeoutSec = 30,
    [string]$Method = 'GET',
    $Body = $null,
    [string]$ContentType = $null,
    [switch]$SkipHttpErrorCheck
  )

  $params = @{
    Uri         = $Uri
    WebSession  = $WebSession
    Headers     = $Headers
    TimeoutSec  = $TimeoutSec
    ErrorAction = 'Stop'
  }

  if ($Method -and $Method.ToUpperInvariant() -ne 'GET') {
    $params['Method'] = $Method
  }
  if ($PSBoundParameters.ContainsKey('Body') -and $null -ne $Body) {
    $params['Body'] = $Body
  }
  if ($ContentType) {
    $params['ContentType'] = $ContentType
  }

  $psMajor = $PSVersionTable.PSVersion.Major

  if ($psMajor -ge 6) {
    if ($SkipHttpErrorCheck -and $psMajor -ge 7) {
      $params['SkipHttpErrorCheck'] = $true
    }
    try {
      return Invoke-WebRequest @params
    } catch {
      if ($SkipHttpErrorCheck) {
        $wrapped = ConvertFrom-WebExceptionResponse -ErrorRecord $_
        if ($null -ne $wrapped) { return $wrapped }
      }
      throw
    }
  }

  $params['UseBasicParsing'] = $true
  try {
    return Invoke-WebRequest @params
  } catch {
    if ($SkipHttpErrorCheck) {
      $wrapped = ConvertFrom-WebExceptionResponse -ErrorRecord $_
      if ($null -ne $wrapped) { return $wrapped }
    }
    throw
  }
}

function Initialize-WebSession {
  param(
    [Parameter(Mandatory=$true)] [string]$WarmupUrl,
    [Parameter(Mandatory=$true)] [hashtable]$Headers,
    [int]$TimeoutSec = 30
  )
  $sess = New-Object Microsoft.PowerShell.Commands.WebRequestSession
  try {
    Invoke-WebRequestCompat -Uri $WarmupUrl -WebSession $sess -Headers $Headers -TimeoutSec $TimeoutSec | Out-Null
  } catch {
    if (Get-Command -Name Write-Log -ErrorAction SilentlyContinue) {
      Write-Log -Level 'WARN' -Message "初始化 Session 時發生例外：$($_.Exception.Message)"
    } else {
      Write-Host "[WARN] 初始化 Session 例外：$($_.Exception.Message)"
    }
  }
  return $sess
}

function Invoke-Get {
  param(
    [Parameter(Mandatory=$true)] [string]$Url,
    [Parameter(Mandatory=$true)] $WebSession,
    [Parameter(Mandatory=$true)] [hashtable]$Headers,
    [int]$TimeoutSec = 30
  )
  return Invoke-WebRequestCompat -Uri $Url -WebSession $WebSession -Headers $Headers -TimeoutSec $TimeoutSec
}

function Invoke-GetWithRetry {
  param(
    [Parameter(Mandatory=$true)] [string]$Url,
    [Parameter(Mandatory=$true)] $WebSession,
    [Parameter(Mandatory=$true)] [hashtable]$Headers,
    [int]$MaxRetry = 3,
    [double]$InitialDelaySec = 3.0,
    [double]$Backoff = 1.5,
    [int]$TimeoutSec = 30
  )

  $attempt = 0
  $delay   = [double]$InitialDelaySec

  while ($attempt -lt $MaxRetry) {
    $attemptNum = $attempt + 1
    try {
      return Invoke-Get -Url $Url -WebSession $WebSession -Headers $Headers -TimeoutSec $TimeoutSec
    } catch {
      $attempt++
      $errMsg = $_.Exception.Message

      if ($attempt -ge $MaxRetry) {
        # Final failure – log then give up
        if (Get-Command -Name Write-Log -ErrorAction SilentlyContinue) {
          Write-Log -Level 'WARN' -Message "  [第 $attemptNum/$MaxRetry 次失敗] 已達重試上限：$errMsg"
        } else {
          Write-Host "[WARN] [第 $attemptNum/$MaxRetry 次失敗] 已達重試上限：$errMsg"
        }
        break
      }

      $sleepSec = [int][math]::Ceiling($delay)
      if (Get-Command -Name Write-Log -ErrorAction SilentlyContinue) {
        Write-Log -Level 'WARN' -Message "  [第 $attemptNum/$MaxRetry 次失敗] $errMsg → ${sleepSec} 秒後進行第 $($attempt + 1)/$MaxRetry 次重試"
      } else {
        Write-Host "[WARN] [第 $attemptNum/$MaxRetry 次失敗] $errMsg → ${sleepSec} 秒後重試"
      }

      Start-Sleep -Seconds $sleepSec
      $delay = [math]::Min($delay * $Backoff, 60.0)
    }
  }
  return $null
}

function Invoke-PostJson {
  <#
  .SYNOPSIS
    POST a JSON string body. On Windows PowerShell 5.1 the body is sent as UTF-8
    bytes with Content-Type application/json; charset=utf-8.
    HTTP error responses (e.g. 403) are returned with StatusCode intact so callers
    (HyLib session refresh) can react without losing the status.
  #>
  param(
    [Parameter(Mandatory=$true)] [string]$Url,
    [Parameter(Mandatory=$true)] $WebSession,
    [Parameter(Mandatory=$true)] [hashtable]$Headers,
    [Parameter(Mandatory=$true)] [string]$JsonBody,
    [int]$TimeoutSec = 30
  )

  $contentType = 'application/json; charset=utf-8'

  # PS 5.x string Body is typically UTF-16; send raw UTF-8 bytes instead.
  if ($PSVersionTable.PSVersion.Major -lt 6) {
    $body = [System.Text.Encoding]::UTF8.GetBytes($JsonBody)
  } else {
    $body = $JsonBody
  }

  return Invoke-WebRequestCompat -Uri $Url -WebSession $WebSession -Headers $Headers `
    -TimeoutSec $TimeoutSec -Method 'POST' -Body $body -ContentType $contentType `
    -SkipHttpErrorCheck
}

function Invoke-PostJsonWithRetry {
  param(
    [Parameter(Mandatory=$true)] [string]$Url,
    [Parameter(Mandatory=$true)] $WebSession,
    [Parameter(Mandatory=$true)] [hashtable]$Headers,
    [Parameter(Mandatory=$true)] [string]$JsonBody,
    [int]$MaxRetry = 3,
    [double]$InitialDelaySec = 3.0,
    [double]$Backoff = 1.5,
    [int]$TimeoutSec = 30
  )

  $attempt = 0
  $delay   = [double]$InitialDelaySec

  while ($attempt -lt $MaxRetry) {
    $attemptNum = $attempt + 1
    try {
      $resp = Invoke-PostJson -Url $Url -WebSession $WebSession -Headers $Headers `
        -JsonBody $JsonBody -TimeoutSec $TimeoutSec

      if ($null -eq $resp) {
        throw 'POST 未回傳回應'
      }

      $statusCode = 0
      try { $statusCode = [int]$resp.StatusCode } catch { $statusCode = 0 }

      # 4xx (e.g. 403 session expiry): return immediately for caller-driven refresh.
      if ($statusCode -ge 400 -and $statusCode -lt 500) {
        return $resp
      }

      # 5xx: treat as retryable failure.
      if ($statusCode -ge 500) {
        throw "HTTP $statusCode"
      }

      return $resp
    } catch {
      $attempt++
      $errMsg = $_.Exception.Message

      if ($attempt -ge $MaxRetry) {
        if (Get-Command -Name Write-Log -ErrorAction SilentlyContinue) {
          Write-Log -Level 'WARN' -Message "  [第 $attemptNum/$MaxRetry 次失敗] 已達重試上限：$errMsg"
        } else {
          Write-Host "[WARN] [第 $attemptNum/$MaxRetry 次失敗] 已達重試上限：$errMsg"
        }
        break
      }

      $sleepSec = [int][math]::Ceiling($delay)
      if (Get-Command -Name Write-Log -ErrorAction SilentlyContinue) {
        Write-Log -Level 'WARN' -Message "  [第 $attemptNum/$MaxRetry 次失敗] $errMsg → ${sleepSec} 秒後進行第 $($attempt + 1)/$MaxRetry 次重試"
      } else {
        Write-Host "[WARN] [第 $attemptNum/$MaxRetry 次失敗] $errMsg → ${sleepSec} 秒後重試"
      }

      Start-Sleep -Seconds $sleepSec
      $delay = [math]::Min($delay * $Backoff, 60.0)
    }
  }
  return $null
}
