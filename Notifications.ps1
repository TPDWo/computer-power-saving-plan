# Notifications.ps1
# 通知请求队列、托盘进程展示、Toast 熔断和气泡兜底。
# worker 与控制命令只写队列，不直接调用 Toast 或创建临时 NotifyIcon。

. (Join-Path $PSScriptRoot 'PathConfig.ps1')
$NotificationPaths = Get-PowerSavingPlanPaths -ProgramRoot $PSScriptRoot
$NotificationQueueDir = $NotificationPaths.NotificationQueueDir
$NotificationLogPath = $NotificationPaths.NotificationLogPath
$NotificationToastLogoPath = $NotificationPaths.LogoPath
$NotificationToastAppId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
$NotificationToastTag = 'PowerSavingPlanStatus'
$NotificationCircuitState = @{
  ToastOpen = $false
  ToastFailureLogged = $false
  ToastClearFailureLogged = $false
  BalloonFailureLogged = $false
}

function Reset-NotificationCircuit {
  $NotificationCircuitState.ToastOpen = $false
  $NotificationCircuitState.ToastFailureLogged = $false
  $NotificationCircuitState.ToastClearFailureLogged = $false
  $NotificationCircuitState.BalloonFailureLogged = $false
}

function Clear-NotificationQueue {
  param([string]$QueueDir = $NotificationQueueDir)
  try {
    if ([string]::IsNullOrWhiteSpace($QueueDir)) { return }
    if (-not [System.IO.Directory]::Exists($QueueDir)) { return }
    foreach ($file in [System.IO.Directory]::GetFiles($QueueDir)) {
      try { [System.IO.File]::Delete($file) } catch { }
    }
  }
  catch { }
}

function Send-NotificationRequest {
  param(
    [string]$Title,
    [string]$Message,
    [switch]$Silent,
    [int]$ExpireSeconds = 60,
    [string]$QueueDir = $NotificationQueueDir,
    [string]$LogPath = $NotificationLogPath,
    [int]$MaxQueueLength = 20
  )
  try {
    if ([string]::IsNullOrWhiteSpace($QueueDir)) { throw '通知队列路径为空。' }
    if (-not [System.IO.Directory]::Exists($QueueDir)) {
      [void][System.IO.Directory]::CreateDirectory($QueueDir)
    }
    $nowUtc = [DateTime]::UtcNow
    $expiresUtc = $nowUtc.AddSeconds([int]$ExpireSeconds)
    $id = [guid]::NewGuid().ToString('N')
    $fileName = '{0}_{1}.json' -f $nowUtc.Ticks, $id
    $filePath = Join-Path $QueueDir $fileName
    $request = [pscustomobject]@{
      Id = $id
      Title = [string]$Title
      Message = [string]$Message
      Silent = [bool]$Silent
      CreatedAtUtc = $nowUtc.ToString('o')
      ExpiresAtUtc = $expiresUtc.ToString('o')
      ExpiresAtUtcTicks = [long]$expiresUtc.Ticks
    }
    Write-AtomicJsonFile -Path $filePath -Object $request
    if ($MaxQueueLength -lt 1) { $MaxQueueLength = 1 }
    $files = @([System.IO.Directory]::GetFiles($QueueDir, '*.json') | Sort-Object)
    while ($files.Count -gt $MaxQueueLength) {
      try { [System.IO.File]::Delete($files[0]) } catch { }
      $files = @($files | Select-Object -Skip 1)
    }
    return $true
  }
  catch {
    Write-NotificationDiagnostic -Message ("通知请求写入失败：{0}" -f $_.Exception.Message) -LogPath $LogPath
    return $false
  }
}

function Get-PendingNotificationRequests {
  param(
    [string]$QueueDir = $NotificationQueueDir,
    [DateTime]$NowUtc = [DateTime]::UtcNow
  )
  $results = New-Object 'System.Collections.Generic.List[object]'
  try {
    if ([string]::IsNullOrWhiteSpace($QueueDir) -or -not [System.IO.Directory]::Exists($QueueDir)) {
      return $results.ToArray()
    }
    $files = @([System.IO.Directory]::GetFiles($QueueDir, '*.json') | Sort-Object)
    foreach ($file in $files) {
      $obj = $null
      try {
        $obj = Get-Content -LiteralPath $file -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
      }
      catch {
        try { [System.IO.File]::Delete($file) } catch { }
        continue
      }
      if ($null -eq $obj -or $null -eq $obj.PSObject.Properties['Title'] -or $null -eq $obj.PSObject.Properties['Message'] -or [string]::IsNullOrWhiteSpace([string]$obj.Title)) {
        try { [System.IO.File]::Delete($file) } catch { }
        continue
      }
      $expiresTicks = [long]0
      $ticksParsed = $false
      if ($null -ne $obj.PSObject.Properties['ExpiresAtUtcTicks']) {
        try {
          $expiresTicks = [long]$obj.ExpiresAtUtcTicks
          $ticksParsed = $true
        }
        catch { $ticksParsed = $false }
      }
      if (-not $ticksParsed) {
        $expires = [DateTime]::MinValue
        $parsed = $false
        if ($null -ne $obj.PSObject.Properties['ExpiresAtUtc']) {
          if ($obj.ExpiresAtUtc -is [DateTime]) {
            $expires = ([DateTime]$obj.ExpiresAtUtc).ToUniversalTime()
            $parsed = $true
          }
          else {
            $parsed = [DateTime]::TryParse([string]$obj.ExpiresAtUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$expires)
            if ($parsed) { $expires = $expires.ToUniversalTime() }
          }
        }
        if (-not $parsed) {
          try { [System.IO.File]::Delete($file) } catch { }
          continue
        }
        $expiresTicks = [long]$expires.Ticks
      }
      if ($expiresTicks -le [long]$NowUtc.Ticks) {
        try { [System.IO.File]::Delete($file) } catch { }
        continue
      }
      $silentValue = $false
      if ($null -ne $obj.PSObject.Properties['Silent']) { $silentValue = [bool]$obj.Silent }
      $results.Add([pscustomobject]@{
        Path = $file
        Title = [string]$obj.Title
        Message = [string]$obj.Message
        Silent = $silentValue
      })
    }
  }
  catch { }
  return $results.ToArray()
}

function Write-NotificationDiagnostic {
  param(
    [string]$Message,
    [string]$LogPath = $NotificationLogPath
  )
  try {
    $logCommand = Get-Command -Name 'Write-Log' -CommandType Function -ErrorAction SilentlyContinue
    if ($null -ne $logCommand) {
      try { Write-Log $Message; return } catch { }
    }
    if ([string]::IsNullOrWhiteSpace($LogPath)) { return }
    $logDir = Split-Path -Parent $LogPath
    if (-not [string]::IsNullOrWhiteSpace($logDir) -and -not [System.IO.Directory]::Exists($logDir)) {
      [void][System.IO.Directory]::CreateDirectory($logDir)
    }
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8 -ErrorAction Stop
  }
  catch { }
}

function Show-SystemToastNotification {
  param(
    [string]$Title,
    [string]$Message,
    [bool]$Silent = $false
  )
  # 系统Toast：短横幅约5秒；同一Tag/Group会被最新通知替换并保留在通知中心。
  [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
  [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null
  $safeTitle = [Security.SecurityElement]::Escape($Title)
  $safeMessage = [Security.SecurityElement]::Escape($Message)
  $logoXml = ''
  if (Test-Path -LiteralPath $NotificationToastLogoPath) {
    $logoUri = ([System.Uri]$NotificationToastLogoPath).AbsoluteUri
    $safeLogoUri = [Security.SecurityElement]::Escape($logoUri)
    $logoXml = "<image placement=`"appLogoOverride`" src=`"$safeLogoUri`" alt=`"功耗控制`"/>"
  }
  $toastXml = "<toast duration=`"short`"><visual><binding template=`"ToastGeneric`">$logoXml<text>$safeTitle</text><text>$safeMessage</text></binding></visual><actions><action content=`"调整功耗`" arguments=`"powersavingplan://adjust`" activationType=`"protocol`"/></actions><audio silent=`"true`"/></toast>"
  $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
  $xml.LoadXml($toastXml)
  $toast = New-Object Windows.UI.Notifications.ToastNotification $xml
  $toast.Tag = $NotificationToastTag
  $toast.Group = $NotificationToastTag
  $toast.SuppressPopup = $Silent
  [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($NotificationToastAppId).Show($toast)
}

function Clear-SystemToastNotification {
  param(
    [string]$LogPath = $NotificationLogPath
  )
  # 清除本程序固定 Tag/Group 的旧系统通知，避免新 Toast 发送失败时通知中心残留上一状态。
  try {
    [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
    [Windows.UI.Notifications.ToastNotificationManager]::History.Remove($NotificationToastTag, $NotificationToastTag, $NotificationToastAppId)
    return $true
  }
  catch {
    if (-not $NotificationCircuitState.ToastClearFailureLogged) {
      $NotificationCircuitState.ToastClearFailureLogged = $true
      Write-NotificationDiagnostic -Message ("清理旧系统通知失败：{0}" -f $_.Exception.Message) -LogPath $LogPath
    }
    return $false
  }
}

function Show-NotificationBalloon {
  param(
    [string]$Title,
    [string]$Message,
    [object]$TrayIcon = $null
  )
  if ($null -eq $TrayIcon) { throw '托盘图标不可用。' }
  $TrayIcon.BalloonTipTitle = $Title
  $TrayIcon.BalloonTipText = $Message
  [void]$TrayIcon.ShowBalloonTip(5000)
}

function Show-NotificationNow {
  param(
    [string]$Title,
    [string]$Message,
    [bool]$Silent = $false,
    [object]$TrayIcon = $null,
    [string]$LogPath = $NotificationLogPath
  )
  if (-not $NotificationCircuitState.ToastOpen) {
    try {
      Show-SystemToastNotification -Title $Title -Message $Message -Silent $Silent
      return $true
    }
    catch {
      $NotificationCircuitState.ToastOpen = $true
      # 新 Toast 发送失败时旧通知不会被同 Tag 覆盖，必须先清掉旧状态通知再降级为气泡。
      [void](Clear-SystemToastNotification -LogPath $LogPath)
      if (-not $NotificationCircuitState.ToastFailureLogged) {
        $NotificationCircuitState.ToastFailureLogged = $true
        Write-NotificationDiagnostic -Message ("Toast通知失败，本托盘会话后续改用气泡提示：{0}" -f $_.Exception.Message) -LogPath $LogPath
      }
    }
  }
  if ($Silent) { return $false }
  try {
    Show-NotificationBalloon -Title $Title -Message $Message -TrayIcon $TrayIcon
    return $true
  }
  catch {
    if (-not $NotificationCircuitState.BalloonFailureLogged) {
      $NotificationCircuitState.BalloonFailureLogged = $true
      Write-NotificationDiagnostic -Message ("备用气泡通知也失败：{0}" -f $_.Exception.Message) -LogPath $LogPath
    }
    return $false
  }
}

function Invoke-NotificationQueue {
  param(
    [object]$TrayIcon = $null,
    [string]$QueueDir = $NotificationQueueDir,
    [int]$MaxPerTick = 3,
    [string]$LogPath = $NotificationLogPath
  )
  $processed = 0
  $requests = @(Get-PendingNotificationRequests -QueueDir $QueueDir)
  foreach ($request in $requests) {
    try {
      [void](Show-NotificationNow -Title $request.Title -Message $request.Message -Silent ([bool]$request.Silent) -TrayIcon $TrayIcon -LogPath $LogPath)
    }
    catch { }
    try { [System.IO.File]::Delete($request.Path) } catch { }
    $processed++
    if ($processed -ge $MaxPerTick) { break }
  }
  return $processed
}

function Complete-NotificationQueue {
  param(
    [object]$TrayIcon = $null,
    [string]$QueueDir = $NotificationQueueDir,
    [int]$BatchSize = 20,
    [int]$MaxBatches = 4,
    [string]$LogPath = $NotificationLogPath
  )
  if ($BatchSize -lt 1) { $BatchSize = 1 }
  if ($MaxBatches -lt 1) { $MaxBatches = 1 }
  $total = 0
  for ($batch = 0; $batch -lt $MaxBatches; $batch++) {
    $processed = Invoke-NotificationQueue -TrayIcon $TrayIcon -QueueDir $QueueDir -MaxPerTick $BatchSize -LogPath $LogPath
    $total += [int]$processed
    if ($processed -lt $BatchSize) { break }
  }
  return $total
}