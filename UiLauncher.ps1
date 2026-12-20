# UiLauncher.ps1
# 托盘和调节界面必须以普通用户权限启动；管理员 worker 不得直接回退为启动管理员界面。

function Get-UserUiLaunchCandidates {
  return @('Explorer', 'ScheduledTask')
}

function Start-ExplorerUiProcess {
  param(
    [Parameter(Mandatory = $true)][string]$LauncherPath
  )
  Start-Process -FilePath "$env:SystemRoot\explorer.exe" -ArgumentList ('"' + $LauncherPath + '"') | Out-Null
  return $true
}

function Start-LimitedTaskUiProcess {
  param(
    [Parameter(Mandatory = $true)][string]$LauncherPath,
    [Parameter(Mandatory = $true)][string]$ProjectRoot,
    [string]$Description = 'PowerSavingPlan 界面',
    [string]$WScriptPath = "$env:SystemRoot\System32\wscript.exe",
    [string]$TaskNamePrefix = 'PowerSavingPlan-Ui'
  )

  if ([string]::IsNullOrWhiteSpace($WScriptPath)) {
    $WScriptPath = "$env:SystemRoot\System32\wscript.exe"
  }
  $service = $null
  $rootFolder = $null
  $definition = $null
  $action = $null
  $task = $null
  $taskName = $TaskNamePrefix + '-' + [guid]::NewGuid().ToString('N')
  $registered = $false

  try {
    $service = New-Object -ComObject Schedule.Service
    $service.Connect()
    $rootFolder = $service.GetFolder('\')
    $currentUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name

    $definition = $service.NewTask(0)
    $definition.RegistrationInfo.Description = $Description
    $definition.Principal.UserId = $currentUser
    # 3 = TASK_LOGON_INTERACTIVE_TOKEN；0 = TASK_RUNLEVEL_LUA（最低权限，不提权）。
    $definition.Principal.LogonType = 3
    $definition.Principal.RunLevel = 0
    $definition.Settings.Enabled = $true
    $definition.Settings.Hidden = $true
    $definition.Settings.AllowDemandStart = $true
    $definition.Settings.DisallowStartIfOnBatteries = $false
    $definition.Settings.StopIfGoingOnBatteries = $false
    $definition.Settings.ExecutionTimeLimit = 'PT1M'

    # 0 = TASK_ACTION_EXEC。
    $action = $definition.Actions.Create(0)
    $action.Path = $WScriptPath
    $action.Arguments = '"' + $LauncherPath + '"'
    $action.WorkingDirectory = $ProjectRoot

    # 6 = TASK_CREATE_OR_UPDATE；交互式令牌、最低权限，不保存密码。
    [void]$rootFolder.RegisterTaskDefinition($taskName, $definition, 6, $currentUser, $null, 3, $null)
    $registered = $true
    $task = $rootFolder.GetTask($taskName)
    $runRequestedAt = Get-Date
    [void]$task.Run($null)
    # 等待任务实际开始运行（或已有新的运行时间）后再删除，避免负载高时任务尚未启动就被清理。
    $startDeadline = (Get-Date).AddSeconds(5)
    while ((Get-Date) -lt $startDeadline) {
      Start-Sleep -Milliseconds 150
      $taskStarted = $false
      try {
        $taskStarted = ([int]$task.State -eq 4) -or ([DateTime]$task.LastRunTime -ge $runRequestedAt.AddSeconds(-1))
      }
      catch { $taskStarted = $false }
      if ($taskStarted) { break }
    }
    Start-Sleep -Milliseconds 300
    return $true
  }
  catch {
    throw "通过当前用户最低权限任务计划启动界面失败：$($_.Exception.Message)"
  }
  finally {
    if ($registered -and $null -ne $rootFolder) {
      try { $rootFolder.DeleteTask($taskName, 0) } catch { }
    }
    foreach ($comObj in @($task, $action, $definition, $rootFolder, $service)) {
      if ($null -ne $comObj) {
        try { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($comObj) } catch { }
      }
    }
  }
}

function Start-UserUiProcess {
  param(
    [Parameter(Mandatory = $true)][string]$LauncherPath,
    [string]$ProjectRoot,
    [string]$Description = 'PowerSavingPlan 界面',
    [string]$WScriptPath = "$env:SystemRoot\System32\wscript.exe"
  )

  if ([string]::IsNullOrWhiteSpace($ProjectRoot)) {
    $ProjectRoot = Split-Path -Parent $LauncherPath
  }
  if (-not [System.IO.File]::Exists($LauncherPath)) {
    throw "找不到界面启动器：$LauncherPath"
  }

  $errors = New-Object System.Collections.Generic.List[string]
  foreach ($candidate in Get-UserUiLaunchCandidates) {
    try {
      if ($candidate -eq 'Explorer') {
        if (Start-ExplorerUiProcess -LauncherPath $LauncherPath) { return 'Explorer' }
        [void]$errors.Add('Explorer：未启动')
      }
      elseif ($candidate -eq 'ScheduledTask') {
        if (Start-LimitedTaskUiProcess -LauncherPath $LauncherPath -ProjectRoot $ProjectRoot -Description $Description -WScriptPath $WScriptPath) {
          return 'ScheduledTask'
        }
        [void]$errors.Add('ScheduledTask：未启动')
      }
    }
    catch {
      [void]$errors.Add($candidate + '：' + $_.Exception.Message)
    }
  }

  throw ('无法以普通权限启动界面，已拒绝从提权进程直接启动界面。尝试结果：' + ($errors -join '；'))
}

# 托盘宿主就绪/心跳记录与健康检查（供界面入口与后台 worker 共用）。
# ui-host.ready 使用 JSON：Version、Pid、StartTimeUtc、HeartbeatUtc。
# 旧版仅含 PID 的 ready 文件按 Legacy 读取，健康检查判为不健康以触发替换。

function ConvertTo-TrayHostUtcDateTime {
  param([AllowNull()][object]$Value)
  if ($null -eq $Value) { return $null }
  if (Get-Command -Name ConvertTo-PowerSettingsUtcDateTime -CommandType Function -ErrorAction SilentlyContinue) {
    return (ConvertTo-PowerSettingsUtcDateTime -Value $Value)
  }
  try {
    if ($Value -is [DateTimeOffset]) { return $Value.UtcDateTime }
    if ($Value -is [DateTime]) {
      $dt = [DateTime]$Value
      if ($dt.Kind -eq [DateTimeKind]::Unspecified) { return [DateTime]::SpecifyKind($dt, [DateTimeKind]::Utc) }
      return $dt.ToUniversalTime()
    }
    $text = [string]$Value
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    $parsed = [DateTime]::MinValue
    if ([DateTime]::TryParse($text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) {
      if ($parsed.Kind -eq [DateTimeKind]::Unspecified) { return [DateTime]::SpecifyKind($parsed, [DateTimeKind]::Utc) }
      return $parsed.ToUniversalTime()
    }
  }
  catch { }
  return $null
}

function Write-TrayHostReadyRecord {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [int]$ProcessId = $PID,
    [DateTime]$HeartbeatUtc = [DateTime]::UtcNow,
    [object]$ProcessStartUtc = $null
  )
  $startUtc = ConvertTo-TrayHostUtcDateTime -Value $ProcessStartUtc
  if ($null -eq $startUtc) {
    try {
      $process = Get-Process -Id $ProcessId -ErrorAction Stop
      $startUtc = $process.StartTime.ToUniversalTime()
    }
    catch { return $false }
  }
  if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
  $payload = [ordered]@{
    Version = 2
    Pid = [int]$ProcessId
    StartTimeUtc = $startUtc.ToString('o')
    HeartbeatUtc = $HeartbeatUtc.ToUniversalTime().ToString('o')
  } | ConvertTo-Json -Compress
  Write-AtomicTextFile -Path $Path -Content $payload
  return $true
}

function Read-TrayHostReadyRecord {
  param([string]$Path)
  try {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    $raw = Read-SharedTextFile -Path $Path
    if ($null -eq $raw) { return $null }
    $text = $raw.Trim().TrimStart([char]0xFEFF)
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    if ($text -match '^\d+$') {
      $legacyPid = 0
      if (-not [int]::TryParse($text, [ref]$legacyPid) -or $legacyPid -le 0) { return $null }
      return [pscustomobject]@{
        Version = 1
        Legacy = $true
        Pid = $legacyPid
        StartTimeUtc = $null
        HeartbeatUtc = $null
      }
    }
    $obj = $text | ConvertFrom-Json -ErrorAction Stop
    if ($null -eq $obj -or $null -eq $obj.PSObject.Properties['Pid']) { return $null }
    $parsedPid = 0
    if (-not [int]::TryParse([string]$obj.Pid, [ref]$parsedPid) -or $parsedPid -le 0) { return $null }
    $startValue = $null
    if ($null -ne $obj.PSObject.Properties['StartTimeUtc']) { $startValue = $obj.StartTimeUtc }
    $heartbeatValue = $null
    if ($null -ne $obj.PSObject.Properties['HeartbeatUtc']) { $heartbeatValue = $obj.HeartbeatUtc }
    $startUtc = ConvertTo-TrayHostUtcDateTime -Value $startValue
    $heartbeatUtc = ConvertTo-TrayHostUtcDateTime -Value $heartbeatValue
    if ($null -eq $startUtc -or $null -eq $heartbeatUtc) { return $null }
    return [pscustomobject]@{
      Version = 2
      Legacy = $false
      Pid = $parsedPid
      StartTimeUtc = $startUtc
      HeartbeatUtc = $heartbeatUtc
    }
  }
  catch { return $null }
}

function Test-TrayHostProcessIdentity {
  param(
    [int]$ProcessId,
    [object]$StartTimeUtc = $null,
    [double]$StartToleranceSeconds = 2.0
  )
  if ($ProcessId -le 0) { return $false }
  $expectedStart = ConvertTo-TrayHostUtcDateTime -Value $StartTimeUtc
  if ($null -eq $expectedStart) { return $false }
  $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
  if ($null -eq $process) { return $false }
  if ([string]$process.ProcessName -notin @('powershell', 'pwsh')) { return $false }
  try {
    $actualStart = $process.StartTime.ToUniversalTime()
    return ([math]::Abs(($actualStart - $expectedStart).TotalSeconds) -le $StartToleranceSeconds)
  }
  catch { return $false }
}

function Get-TrayHostHealthCheck {
  param(
    [string]$ReadyPath,
    [double]$HeartbeatTimeoutSeconds = 15,
    [DateTime]$NowUtc = [DateTime]::UtcNow
  )
  if ([string]::IsNullOrWhiteSpace($ReadyPath)) {
    return [pscustomobject]@{ Healthy = $false; Reason = 'ready 路径为空'; Record = $null; HeartbeatAgeSeconds = $null }
  }
  # 不先判断文件是否存在再读取，避免两次检查之间恰好遇到原子替换时误报“不存在”；
  # Read-TrayHostReadyRecord 内部已对原子替换期间的瞬时缺失/共享冲突做有限重试。
  $record = Read-TrayHostReadyRecord -Path $ReadyPath
  if ($null -eq $record) {
    $reason = if ([System.IO.File]::Exists($ReadyPath)) { 'ready 文件读取失败或内容损坏' } else { 'ready 文件不存在' }
    return [pscustomobject]@{ Healthy = $false; Reason = $reason; Record = $null; HeartbeatAgeSeconds = $null }
  }
  if ([bool]$record.Legacy) {
    return [pscustomobject]@{ Healthy = $false; Reason = '旧版纯 PID ready 文件'; Record = $record; HeartbeatAgeSeconds = $null }
  }
  $nowValue = $NowUtc.ToUniversalTime()
  $ageSeconds = ($nowValue - [DateTime]$record.HeartbeatUtc).TotalSeconds
  if ($ageSeconds -lt -5) {
    return [pscustomobject]@{ Healthy = $false; Reason = ('心跳时间超前 {0:N1} 秒' -f (-$ageSeconds)); Record = $record; HeartbeatAgeSeconds = $ageSeconds }
  }
  if ($ageSeconds -gt $HeartbeatTimeoutSeconds) {
    return [pscustomobject]@{ Healthy = $false; Reason = ('心跳已过期 {0:N1} 秒（阈值 {1} 秒）' -f $ageSeconds, $HeartbeatTimeoutSeconds); Record = $record; HeartbeatAgeSeconds = $ageSeconds }
  }
  if (-not (Test-TrayHostProcessIdentity -ProcessId $record.Pid -StartTimeUtc $record.StartTimeUtc)) {
    return [pscustomobject]@{ Healthy = $false; Reason = ('PID={0} 不存在、不是 PowerShell 或启动时间不匹配' -f $record.Pid); Record = $record; HeartbeatAgeSeconds = $ageSeconds }
  }
  return [pscustomobject]@{ Healthy = $true; Reason = ''; Record = $record; HeartbeatAgeSeconds = $ageSeconds }
}

function Test-TrayHostHealthy {
  param(
    [string]$ReadyPath,
    [double]$HeartbeatTimeoutSeconds = 15,
    [DateTime]$NowUtc = [DateTime]::UtcNow
  )
  $check = Get-TrayHostHealthCheck -ReadyPath $ReadyPath -HeartbeatTimeoutSeconds $HeartbeatTimeoutSeconds -NowUtc $NowUtc
  return [bool]$check.Healthy
}

function Test-TrayHostUnhealthyConfirmed {
  # 防止单次瞬时读取失败或短暂卡顿直接杀掉健康托盘宿主：必须连续失败达到阈值且持续足够时间。
  param(
    [int]$FailureCount,
    [double]$UnhealthySeconds,
    [int]$FailureThreshold = 3,
    [double]$ConfirmSeconds = 10
  )
  if ($FailureCount -lt $FailureThreshold) { return $false }
  return ($UnhealthySeconds -ge $ConfirmSeconds)
}

function Get-PowerSavingTrayHostProcessInfo {
  param([int]$ProcessId)
  try {
    return Get-CimInstance Win32_Process -Filter ('ProcessId = ' + [int]$ProcessId) -ErrorAction Stop
  }
  catch { return $null }
}

function Test-PowerSavingTrayHostOwnership {
  param(
    [int]$ProcessId,
    [string]$ScriptPath = ''
  )
  $info = Get-PowerSavingTrayHostProcessInfo -ProcessId $ProcessId
  if ($null -eq $info) { return $false }
  $commandLine = [string]$info.CommandLine
  if ([string]::IsNullOrWhiteSpace($commandLine)) { return $false }
  if ($commandLine -notmatch '(?i)(^|\s)-TrayHost(\s|$)') { return $false }
  if ([string]::IsNullOrWhiteSpace($ScriptPath)) {
    return ($commandLine -match '(?i)PowerControlUi\.ps1')
  }
  $fullScriptPath = ''
  try { $fullScriptPath = [System.IO.Path]::GetFullPath($ScriptPath) } catch { $fullScriptPath = $ScriptPath }
  if ($commandLine.IndexOf($fullScriptPath, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
  # 兼容命令行里使用短路径或仅脚本文件名的情况，但必须同时包含脚本名。
  $scriptName = [System.IO.Path]::GetFileName($fullScriptPath)
  return (-not [string]::IsNullOrWhiteSpace($scriptName) -and $commandLine.IndexOf($scriptName, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
}

function Stop-StalePowerSavingTrayHost {
  param(
    [string]$ReadyPath,
    [string]$ScriptPath = '',
    [double]$MinimumAgeSeconds = 2.0
  )
  $stoppedPids = New-Object 'System.Collections.Generic.List[int]'
  $candidatePids = New-Object 'System.Collections.Generic.List[int]'
  $verifiedOwnershipPids = New-Object 'System.Collections.Generic.HashSet[int]'
  $record = Read-TrayHostReadyRecord -Path $ReadyPath
  if ($null -ne $record -and $record.Pid -ne $PID -and -not $candidatePids.Contains([int]$record.Pid)) {
    $candidatePids.Add([int]$record.Pid)
  }
  if (-not [string]::IsNullOrWhiteSpace($ScriptPath)) {
    try {
      $fullScriptPath = [System.IO.Path]::GetFullPath($ScriptPath)
      $scriptName = [System.IO.Path]::GetFileName($fullScriptPath)
      $allProcesses = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'powershell.exe' OR Name = 'pwsh.exe'" -ErrorAction Stop)
      foreach ($info in $allProcesses) {
        if ([int]$info.ProcessId -eq $PID) { continue }
        $commandLine = [string]$info.CommandLine
        if ([string]::IsNullOrWhiteSpace($commandLine)) { continue }
        if ($commandLine -notmatch '(?i)(^|\s)-TrayHost(\s|$)') { continue }
        $matchesScript = ($commandLine.IndexOf($fullScriptPath, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
          ($commandLine.IndexOf($scriptName, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
        if ($matchesScript) {
          $matchedPid = [int]$info.ProcessId
          [void]$verifiedOwnershipPids.Add($matchedPid)
          if (-not $candidatePids.Contains($matchedPid)) {
            $candidatePids.Add($matchedPid)
          }
        }
      }
    }
    catch { }
  }

  foreach ($candidatePid in $candidatePids) {
    $process = Get-Process -Id $candidatePid -ErrorAction SilentlyContinue
    if ($null -eq $process) { continue }
    if ([string]$process.ProcessName -notin @('powershell', 'pwsh')) { continue }
    if ($null -ne $record -and [int]$record.Pid -eq $candidatePid -and -not [bool]$record.Legacy) {
      if (-not (Test-TrayHostProcessIdentity -ProcessId $candidatePid -StartTimeUtc $record.StartTimeUtc)) { continue }
    }
    else {
      try {
        $ageSeconds = ([DateTime]::UtcNow - $process.StartTime.ToUniversalTime()).TotalSeconds
        if ($ageSeconds -lt $MinimumAgeSeconds) { continue }
      }
      catch { continue }
    }
    if (-not $verifiedOwnershipPids.Contains($candidatePid) -and -not (Test-PowerSavingTrayHostOwnership -ProcessId $candidatePid -ScriptPath $ScriptPath)) { continue }
    try {
      Stop-Process -Id $candidatePid -Force -ErrorAction Stop
      $deadline = (Get-Date).AddSeconds(2)
      while ((Get-Date) -lt $deadline) {
        if ($null -eq (Get-Process -Id $candidatePid -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Milliseconds 80
      }
      if ($null -eq (Get-Process -Id $candidatePid -ErrorAction SilentlyContinue)) {
        $stoppedPids.Add($candidatePid)
      }
    }
    catch { }
  }

  if ($stoppedPids.Count -gt 0) {
    try {
      $latestRecord = Read-TrayHostReadyRecord -Path $ReadyPath
      if ($null -eq $latestRecord -or $stoppedPids.Contains([int]$latestRecord.Pid)) {
        Remove-Item -LiteralPath $ReadyPath -Force -ErrorAction SilentlyContinue
      }
    }
    catch { }
    return $true
  }
  return $false
}
