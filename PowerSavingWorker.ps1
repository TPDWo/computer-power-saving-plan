# PowerSavingWorker.ps1（纯手动 / 外部工具箱联动版）
# 仅通过命令开关：-On 启动，-Off 停止并恢复；不检测供电模式来自动启停。
# -On  ：启动后台worker，关闭睿频，按电量、CPU负载和放电功率动态分配CPU资源。
# -Off ：停止后台worker，恢复原电源方案并删除专用省电方案。
# 运行模式由 linkage-settings.json 决定：Manual（默认纯手动）或 Toolbox（外部工具箱联动）。
# 联动模式仅在启动/重联动后等待环境稳定，运行中外部切走方案时让出并退出，不自动重启。
# 通知中心提供“调整功耗”按钮；配置文件由右下角调节窗口写入，worker约5秒内读取。
# 放电功率仅用于反馈调节；没有放电数据时保持当前CPU上限，不会自动退出。
#
# 注意：所选瓦数是控制目标（软上限），不是硬件功耗墙。屏幕、独显、外设等使基础功耗超过目标时，
# 脚本会通知，但不会自动关闭程序或改变屏幕亮度。
#
# 执行程序：C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe
# 开启参数：-NoProfile -ExecutionPolicy Bypass -File "<程序目录>\PowerSavingWorker.ps1" -On
# 关闭参数：-NoProfile -ExecutionPolicy Bypass -File "<程序目录>\PowerSavingWorker.ps1" -Off
# 安装版命令行入口：PowerSavingPlan.exe -On / -Off
# 用户数据目录：%LocalAppData%\PowerSavingPlan

[CmdletBinding()]
param(
  [switch]$On,
  [switch]$Off,
  [Parameter(DontShow = $true)]
  [switch]$Worker
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PathConfig.ps1')
. (Join-Path $PSScriptRoot 'SettingsValidation.ps1')
. (Join-Path $PSScriptRoot 'ProcessMutex.ps1')
. (Join-Path $PSScriptRoot 'AtomicFileWrite.ps1')
. (Join-Path $PSScriptRoot 'Notifications.ps1')
. (Join-Path $PSScriptRoot 'SensorQuality.ps1')
. (Join-Path $PSScriptRoot 'ControlAlgorithm.ps1')
. (Join-Path $PSScriptRoot 'LinkageMode.ps1')
. (Join-Path $PSScriptRoot 'UiLauncher.ps1')
$AppPaths = Get-PowerSavingPlanPaths -ProgramRoot $PSScriptRoot
$PowerShellExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$PlanName = '动态省电'
$BoostGuid = 'be337238-0d82-4146-a960-4f3749d470c7'
$EppGuid = '36687f9e-e3a5-4dbf-b1dc-15eb381c6863'
$EppValue = 75
$InitialMaxCpu = 60
$MinimumMaxCpu = 20
$MaximumMaxCpu = 90
$MaximumTargetWatts = 18.0
$MinimumTargetWatts = 12.0
$SettingsPath = $AppPaths.SettingsPath
$LinkageSettingsPath = $AppPaths.LinkageSettingsPath
$LinkageRearmPath = $AppPaths.LinkageRearmPath
$UiHostLauncherPath = $AppPaths.UiHostLauncherPath
$TrayHostReadyPath = $AppPaths.ReadyPath
$TrayHostScriptPath = Join-Path $PSScriptRoot 'PowerControlUi.ps1'
$TrayHealthCheckIntervalSeconds = 2
$TrayLaunchGraceSeconds = 6
$TrayRestartCooldownSeconds = 10
$SampleSeconds = 5
$AdjustSeconds = 30
$SchemeCheckSeconds = 30
$HeartbeatWriteSeconds = 10
$StatusRefreshSeconds = 10
$LogDir = $AppPaths.LogDir
$LogPath = $AppPaths.LogPath
$OldLogPath = $AppPaths.OldLogPath
$StatusPath = $AppPaths.StatusPath
$StatePath = $AppPaths.StatePath
$ControlMemoryPath = $AppPaths.ControlMemoryPath
$TransactionPath = $AppPaths.TransactionPath
$StopPath = $AppPaths.StopPath
$ControlMutexName = 'Global\PowerSavingPlan.Control'
$WorkerMutexName = 'Global\PowerSavingPlan.Worker'
$ControlMutexTimeoutSeconds = 10
$WorkerStartupTimeoutSeconds = 15
$WorkerHeartbeatTimeoutSeconds = 30
$WorkerStopWaitSeconds = 12
$script:WarnedSettings = @{}
$script:LastRunningStatusBodies = @{}

function Initialize-Files {
  try {
    if (-not [System.IO.Directory]::Exists($LogDir)) {
      [void][System.IO.Directory]::CreateDirectory($LogDir)
    }
    return $true
  }
  catch {
    return $false
  }
}

$script:LastValidControlSettings = $null
$script:LastSettingsError = ''
$script:LastLinkageError = ''
$script:LastLinkageMode = $script:LinkageModeManual

function Copy-ControlSettings {
  param([object]$Settings)
  return [pscustomobject]@{
    MaximumTargetWatts = [double]$Settings.MaximumTargetWatts
    AutoAdjust = [bool]$Settings.AutoAdjust
    SchemaVersion = [int]$Settings.SchemaVersion
    Revision = [int]$Settings.Revision
  }
}

function Read-ControlSettings {
  $defaultSettings = [pscustomobject]@{
    MaximumTargetWatts = [double]$script:WattsDefault
    AutoAdjust = $true
    SchemaVersion = 1
    Revision = 0
  }
  $fallback = Copy-ControlSettings -Settings $defaultSettings
  if ($null -ne $script:LastValidControlSettings) {
    $fallback = Copy-ControlSettings -Settings $script:LastValidControlSettings
  }

  $parsed = Read-PowerSettingsFile -Path $SettingsPath
  if (-not $parsed.FileExists) {
    $missingMessage = '功耗设置文件不存在，继续使用当前有效设置。'
    if ($script:LastSettingsError -ne $missingMessage) {
      Write-Log $missingMessage
      $script:LastSettingsError = $missingMessage
    }
    if ($null -eq $script:LastValidControlSettings) {
      $script:LastValidControlSettings = Copy-ControlSettings -Settings $defaultSettings
    }
    return [pscustomobject]@{
      MaximumTargetWatts = [double]$fallback.MaximumTargetWatts
      AutoAdjust = [bool]$fallback.AutoAdjust
      SchemaVersion = [int]$fallback.SchemaVersion
      Revision = [int]$fallback.Revision
      ReadSucceeded = $false
      ErrorMessage = $missingMessage
      ErrorRevision = 0
    }
  }

  if (-not $parsed.Success) {
    $errorMessage = '功耗设置读取失败，继续使用上次有效设置：' + $parsed.ErrorMessage
    if ($script:LastSettingsError -ne $errorMessage) {
      Write-Log $errorMessage
      $script:LastSettingsError = $errorMessage
    }
    return [pscustomobject]@{
      MaximumTargetWatts = [double]$fallback.MaximumTargetWatts
      AutoAdjust = [bool]$fallback.AutoAdjust
      SchemaVersion = [int]$fallback.SchemaVersion
      Revision = [int]$fallback.Revision
      ReadSucceeded = $false
      ErrorMessage = $errorMessage
      ErrorRevision = [int]$parsed.Revision
    }
  }

  $validSettings = [pscustomobject]@{
    MaximumTargetWatts = [double]$parsed.MaximumTargetWatts
    AutoAdjust = [bool]$parsed.AutoAdjust
    SchemaVersion = [int]$parsed.SchemaVersion
    Revision = [int]$parsed.Revision
  }
  $script:LastValidControlSettings = Copy-ControlSettings -Settings $validSettings
  if (-not [string]::IsNullOrEmpty($script:LastSettingsError)) {
    Write-Log '功耗设置已恢复有效。'
    $script:LastSettingsError = ''
  }
  return [pscustomobject]@{
    MaximumTargetWatts = [double]$validSettings.MaximumTargetWatts
    AutoAdjust = [bool]$validSettings.AutoAdjust
    SchemaVersion = [int]$validSettings.SchemaVersion
    Revision = [int]$validSettings.Revision
    ReadSucceeded = $true
    ErrorMessage = ''
    ErrorRevision = 0
  }
}

function Get-CurrentLinkageSettings {
  $parsed = Read-LinkageSettingsFile -Path $LinkageSettingsPath
  if (-not $parsed.Success) {
    $errorMessage = '联动设置读取失败，已回退为纯手动：' + $parsed.ErrorMessage
    if ($script:LastLinkageError -ne $errorMessage) {
      Write-Log $errorMessage
      $script:LastLinkageError = $errorMessage
    }
    $script:LastLinkageMode = $script:LinkageModeManual
    return [pscustomobject]@{
      Mode = $script:LinkageModeManual
      ReadSucceeded = $false
      FileExists = [bool]$parsed.FileExists
      IsDefault = $false
      ErrorMessage = $errorMessage
    }
  }
  if (-not [string]::IsNullOrEmpty($script:LastLinkageError)) {
    Write-Log '联动设置已恢复有效。'
    $script:LastLinkageError = ''
  }
  $script:LastLinkageMode = [string]$parsed.Mode
  return [pscustomobject]@{
    Mode = [string]$parsed.Mode
    ReadSucceeded = $true
    FileExists = [bool]$parsed.FileExists
    IsDefault = [bool]$parsed.IsDefault
    ErrorMessage = ''
  }
}

function Get-WorkerLinkageSnapshot {
  param([AllowNull()][string]$ActiveSchemeGuid = $null)
  $scheme = $ActiveSchemeGuid
  if ($null -eq $scheme) { $scheme = Get-ActiveSchemeGuid }
  $gpu = Get-GpuStateSignature
  if ($null -eq $gpu) { $gpu = '' }
  $display = Get-LinkageDisplaySignature
  if ($null -eq $display) { $display = '' }
  return New-LinkageEnvironmentSnapshot -ActiveSchemeGuid $scheme -GpuSignature $gpu -DisplaySignature $display
}

function Set-StateMemberValue {
  param([Parameter(Mandatory = $true)][object]$Object, [Parameter(Mandatory = $true)][string]$Name, [AllowNull()][object]$Value)
  if ($null -eq $Object.PSObject.Properties[$Name]) {
    $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
  }
  else {
    $Object.$Name = $Value
  }
}

function Update-WorkerConfigReceipt {
  param(
    [Parameter(Mandatory = $true)][object]$State,
    [Parameter(Mandatory = $true)][object]$Control,
    [DateTime]$NowUtc = [DateTime]::UtcNow
  )
  $result = [pscustomobject]@{
    ControlChanged = $false
    ReceiptChanged = $false
    ErrorChanged = $false
    ErrorCleared = $false
  }

  if ([bool]$Control.ReadSucceeded) {
    $newCap = [double]$Control.MaximumTargetWatts
    $newAuto = [bool]$Control.AutoAdjust
    $controlChanged = ($newCap -ne [double]$State.MaximumTargetWatts -or $newAuto -ne [bool]$State.AutoAdjust)
    $receiptMatches = $false
    if (Test-PowerSettingsHasReceipt -State $State) {
      $appliedRevision = [int](Get-PowerSettingsPropertyValue -Object $State -Name 'AppliedConfigRevision')
      $appliedSchema = [int](Get-PowerSettingsPropertyValue -Object $State -Name 'AppliedConfigSchemaVersion')
      $receiptMatches = (
        $appliedRevision -eq [int]$Control.Revision -and
        $appliedSchema -eq [int]$Control.SchemaVersion -and
        [math]::Abs([double]$State.MaximumTargetWatts - $newCap) -le 1e-9 -and
        [bool]$State.AutoAdjust -eq $newAuto
      )
    }

    if ($controlChanged) {
      $State.MaximumTargetWatts = $newCap
      $State.AutoAdjust = $newAuto
      $result.ControlChanged = $true
    }
    if (-not $receiptMatches -or $controlChanged) {
      Set-StateMemberValue -Object $State -Name 'AppliedConfigSchemaVersion' -Value ([int]$Control.SchemaVersion)
      Set-StateMemberValue -Object $State -Name 'AppliedConfigRevision' -Value ([int]$Control.Revision)
      Set-StateMemberValue -Object $State -Name 'ConfigAppliedAtUtc' -Value $NowUtc.ToString('o')
      $result.ReceiptChanged = $true
    }

    $oldError = [string](Get-PowerSettingsPropertyValue -Object $State -Name 'ConfigApplyError')
    $oldErrorRevisionRaw = Get-PowerSettingsPropertyValue -Object $State -Name 'ConfigApplyErrorRevision'
    $oldErrorRevision = 0
    if ($null -ne $oldErrorRevisionRaw) {
      [void][int]::TryParse([string]$oldErrorRevisionRaw, [ref]$oldErrorRevision)
    }
    if (-not [string]::IsNullOrEmpty($oldError) -or $oldErrorRevision -ne 0) {
      Set-StateMemberValue -Object $State -Name 'ConfigApplyError' -Value ''
      Set-StateMemberValue -Object $State -Name 'ConfigApplyErrorRevision' -Value 0
      Set-StateMemberValue -Object $State -Name 'ConfigApplyErrorAtUtc' -Value ''
      $result.ErrorCleared = $true
    }
  }
  else {
    $errorText = [string]$Control.ErrorMessage
    $errorRevision = [int]$Control.ErrorRevision
    $oldError = [string](Get-PowerSettingsPropertyValue -Object $State -Name 'ConfigApplyError')
    $oldErrorRevisionRaw = Get-PowerSettingsPropertyValue -Object $State -Name 'ConfigApplyErrorRevision'
    $oldErrorRevision = 0
    if ($null -ne $oldErrorRevisionRaw) {
      [void][int]::TryParse([string]$oldErrorRevisionRaw, [ref]$oldErrorRevision)
    }
    $oldErrorAt = [string](Get-PowerSettingsPropertyValue -Object $State -Name 'ConfigApplyErrorAtUtc')
    if ($oldError -ne $errorText -or $oldErrorRevision -ne $errorRevision -or [string]::IsNullOrEmpty($oldErrorAt)) {
      Set-StateMemberValue -Object $State -Name 'ConfigApplyError' -Value $errorText
      Set-StateMemberValue -Object $State -Name 'ConfigApplyErrorRevision' -Value $errorRevision
      Set-StateMemberValue -Object $State -Name 'ConfigApplyErrorAtUtc' -Value $NowUtc.ToString('o')
      $result.ErrorChanged = $true
    }
  }
  return $result
}

function Wait-WorkerInterval {
  param([double]$Seconds)
  # 分段等待并优先响应停止请求，使托盘“关闭程序”后 worker 能在 1 秒内开始恢复电源方案。
  if ($Seconds -le 0) { return }
  $deadline = (Get-Date).AddSeconds($Seconds)
  while ($true) {
    if (Test-Path -LiteralPath $StopPath) { return }
    $remainingMs = ($deadline - (Get-Date)).TotalMilliseconds
    if ($remainingMs -le 0) { return }
    $sleepMs = [int][math]::Min(200.0, $remainingMs)
    if ($sleepMs -gt 0) { Start-Sleep -Milliseconds $sleepMs }
  }
}

function Initialize-TrayIcon {
  if (-not (Test-Path -LiteralPath $UiHostLauncherPath)) {
    throw "找不到预加载托盘启动器：$UiHostLauncherPath"
  }
  # 调节窗口只读写用户目录下的配置，不需要管理员权限。
  # worker 已提权，必须先通过桌面 Shell 或当前用户最低权限任务启动托盘；
  # 两种安全方式都失败时直接报错并回滚，绝不回退为从管理员进程启动 wscript.exe。
  $launchMethod = Start-UserUiProcess -LauncherPath $UiHostLauncherPath -ProjectRoot $PSScriptRoot -Description '预加载托盘界面'
  if ($launchMethod -eq 'ScheduledTask') {
    Write-Log '桌面 Shell 启动托盘失败，已通过当前用户最低权限任务计划启动托盘（未使用管理员权限）。'
  }
}

function Test-IsAdministrator {
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  $principal = New-Object Security.Principal.WindowsPrincipal($identity)
  return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Log {
  param([string]$Message)
  # 日志是诊断辅助，任何失败都不能阻断电源控制、worker 循环或恢复流程。
  try {
    if (-not (Initialize-Files)) { return }
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    try {
      if ([System.IO.File]::Exists($LogPath) -and ((Get-Item -LiteralPath $LogPath -ErrorAction Stop).Length -gt 2MB)) {
        try {
          Move-Item -LiteralPath $LogPath -Destination $OldLogPath -Force -ErrorAction Stop
        }
        catch {
          # 日志轮转失败时继续写当前日志文件，不打断调用方。
        }
      }
    }
    catch { }
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
      try {
        Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8 -ErrorAction Stop
        break
      }
      catch {
        if ($attempt -lt 2) { Start-Sleep -Milliseconds 30 }
      }
    }
  }
  catch { }
}

function Get-ActiveSchemeGuid {
  $text = (& powercfg /getactivescheme) -join "`n"
  $match = [regex]::Match($text, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')
  if (-not $match.Success) { throw "无法读取当前电源方案：$text" }
  return $match.Value.ToLowerInvariant()
}

function Test-SchemeExists {
  param([string]$Guid)
  if ([string]::IsNullOrWhiteSpace($Guid)) { return $false }
  $text = (& powercfg /list) -join "`n"
  return $text -match [regex]::Escape($Guid)
}

function Set-ActiveScheme {
  param([string]$Guid)
  & powercfg /setactive $Guid | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "切换电源方案失败：$Guid" }
}

function Set-BalancedScheme {
  & powercfg /setactive SCHEME_BALANCED | Out-Null
  if ($LASTEXITCODE -ne 0) { throw '切换默认平衡电源方案失败。' }
}

function Remove-PowerScheme {
  param([string]$Guid)
  if ([string]::IsNullOrWhiteSpace($Guid)) { return }
  & powercfg /delete $Guid | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "删除电源方案失败：$Guid" }
}

function Get-SchemeGuidsByName {
  param([string]$Name)
  if ([string]::IsNullOrWhiteSpace($Name)) { return @() }
  $text = (& powercfg /list) -join "`n"
  $results = New-Object 'System.Collections.Generic.List[string]'
  foreach ($line in ($text -split "`r?`n")) {
    $match = [regex]::Match($line, '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\s*[\(（](.*)[\)）]')
    if ($match.Success) {
      $entryName = $match.Groups[2].Value.Trim()
      if ($entryName -eq $Name) { $results.Add($match.Groups[1].Value.ToLowerInvariant()) }
    }
  }
  return @($results.ToArray())
}

function Restore-ActiveSchemeAfterSaver {
  param(
    [string]$OriginalGuid,
    [string]$AvoidGuid
  )
  if (-not [string]::IsNullOrWhiteSpace($OriginalGuid) -and (Test-SchemeExists -Guid $OriginalGuid)) {
    Set-ActiveScheme -Guid $OriginalGuid
    $activeNow = Get-ActiveSchemeGuid
    if ($activeNow -ne $OriginalGuid) {
      throw "恢复原电源方案后校验失败：期望 $OriginalGuid，实际 $activeNow"
    }
    return 'Original'
  }
  Set-BalancedScheme
  $activeNow = Get-ActiveSchemeGuid
  if (-not [string]::IsNullOrWhiteSpace($AvoidGuid) -and $activeNow -eq $AvoidGuid) {
    throw "回退默认平衡电源方案失败：仍在使用待清理方案 $AvoidGuid。"
  }
  return 'Balanced'
}

function Save-State {
  param([object]$State)
  Write-AtomicJsonFile -Path $StatePath -Object $State
}

function Get-StateContentSignature {
  param([Parameter(Mandatory = $true)][object]$State)
  $content = [ordered]@{}
  foreach ($property in $State.PSObject.Properties) {
    if ($property.Name -eq 'HeartbeatUtc') { continue }
    $content[$property.Name] = $property.Value
  }
  return ($content | ConvertTo-Json -Depth 6 -Compress)
}

function Save-WorkerStateWhenNeeded {
  param(
    [Parameter(Mandatory = $true)][object]$State,
    [AllowEmptyString()][string]$LastSignature = '',
    [DateTime]$LastWriteUtc = [DateTime]::MinValue,
    [DateTime]$NowUtc = [DateTime]::UtcNow,
    [double]$HeartbeatIntervalSeconds = 10
  )
  $now = $NowUtc
  if ($now.Kind -eq [DateTimeKind]::Unspecified) {
    $now = [DateTime]::SpecifyKind($now, [DateTimeKind]::Utc)
  }
  $now = $now.ToUniversalTime()
  $lastWrite = $LastWriteUtc
  if ($lastWrite.Kind -eq [DateTimeKind]::Unspecified) {
    $lastWrite = [DateTime]::SpecifyKind($lastWrite, [DateTimeKind]::Utc)
  }
  $heartbeatDue = (($lastWrite -eq [DateTime]::MinValue) -or (($now - $lastWrite.ToUniversalTime()).TotalSeconds -ge $HeartbeatIntervalSeconds))
  $signature = Get-StateContentSignature -State $State
  if ($signature -eq $LastSignature -and -not $heartbeatDue) {
    return [pscustomobject]@{
      Written = $false
      Signature = $LastSignature
      LastWriteUtc = $LastWriteUtc
    }
  }
  Set-StateMemberValue -Object $State -Name 'HeartbeatUtc' -Value $now.ToString('o')
  Save-State -State $State
  return [pscustomobject]@{
    Written = $true
    Signature = $signature
    LastWriteUtc = $now
  }
}

function Test-SchemeCheckDue {
  param(
    [DateTime]$NowUtc = [DateTime]::UtcNow,
    [DateTime]$LastCheckUtc = [DateTime]::MinValue,
    [switch]$Force,
    [double]$IntervalSeconds = 30
  )
  if ($Force) { return $true }
  if ($LastCheckUtc -eq [DateTime]::MinValue) { return $true }
  return (($NowUtc.ToUniversalTime() - $LastCheckUtc.ToUniversalTime()).TotalSeconds -ge $IntervalSeconds)
}

function Read-State {
  if (-not (Test-Path -LiteralPath $StatePath)) { return $null }
  try {
    return Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
  }
  catch {
    return $null
  }
}

function Read-Transaction {
  if (-not (Test-Path -LiteralPath $TransactionPath)) { return $null }
  try {
    $transaction = Get-Content -LiteralPath $TransactionPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $transaction) { throw '内容为空。' }
    return $transaction
  }
  catch {
    throw "电源方案事务文件损坏，无法安全判断是否需要恢复：$($_.Exception.Message)"
  }
}

function Save-Transaction {
  param([object]$Transaction)
  if ($null -ne $Transaction.PSObject.Properties['UpdatedAtUtc']) {
    $Transaction.UpdatedAtUtc = [DateTime]::UtcNow.ToString('o')
  }
  Write-AtomicJsonFile -Path $TransactionPath -Object $Transaction
}

function New-PowerTransaction {
  param(
    [string]$OriginalGuid,
    [string]$SaverGuid = '',
    [string]$WorkerInstanceId = '',
    [string]$TransactionId = '',
    [string]$Stage = 'Preparing'
  )
  if ([string]::IsNullOrWhiteSpace($TransactionId)) {
    $TransactionId = [guid]::NewGuid().ToString('N')
  }
  $now = [DateTime]::UtcNow.ToString('o')
  return [pscustomobject]@{
    Version = 1
    TransactionId = $TransactionId
    Stage = $Stage
    OriginalSchemeGuid = $OriginalGuid
    SaverSchemeGuid = $SaverGuid
    PlanName = $PlanName
    CreatedAtUtc = $now
    UpdatedAtUtc = $now
    WorkerInstanceId = $WorkerInstanceId
    Attempts = 0
    LastError = ''
  }
}

function Complete-TransactionObject {
  param(
    [object]$Transaction,
    [object]$State = $null
  )
  $now = [DateTime]::UtcNow.ToString('o')
  $defaults = [ordered]@{
    Version = 1
    TransactionId = ''
    Stage = 'Active'
    OriginalSchemeGuid = ''
    SaverSchemeGuid = ''
    PlanName = $PlanName
    CreatedAtUtc = $now
    UpdatedAtUtc = $now
    WorkerInstanceId = ''
    Attempts = 0
    LastError = ''
  }
  foreach ($key in $defaults.Keys) {
    if ($null -eq $Transaction.PSObject.Properties[$key]) {
      $Transaction | Add-Member -NotePropertyName $key -NotePropertyValue $defaults[$key] -Force
    }
  }
  if ([string]::IsNullOrWhiteSpace([string]$Transaction.TransactionId)) {
    $Transaction.TransactionId = [guid]::NewGuid().ToString('N')
  }
  if ($null -ne $State) {
    if ([string]::IsNullOrWhiteSpace([string]$Transaction.OriginalSchemeGuid) -and $null -ne $State.PSObject.Properties['OriginalSchemeGuid']) {
      $Transaction.OriginalSchemeGuid = [string]$State.OriginalSchemeGuid
    }
    if ([string]::IsNullOrWhiteSpace([string]$Transaction.SaverSchemeGuid) -and $null -ne $State.PSObject.Properties['SaverSchemeGuid']) {
      $Transaction.SaverSchemeGuid = [string]$State.SaverSchemeGuid
    }
    if ([string]::IsNullOrWhiteSpace([string]$Transaction.WorkerInstanceId) -and $null -ne $State.PSObject.Properties['WorkerInstanceId']) {
      $Transaction.WorkerInstanceId = [string]$State.WorkerInstanceId
    }
  }
  if ([string]::IsNullOrWhiteSpace([string]$Transaction.PlanName)) {
    $Transaction.PlanName = $PlanName
  }
  return $Transaction
}

function ConvertTo-UtcDateTime {
  param([string]$Text)
  if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
  $parsed = [DateTime]::MinValue
  if ([DateTime]::TryParse($Text, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) {
    return $parsed.ToUniversalTime()
  }
  if ([DateTime]::TryParse($Text, [System.Globalization.CultureInfo]::CurrentCulture, [System.Globalization.DateTimeStyles]::AssumeLocal, [ref]$parsed)) {
    return $parsed.ToUniversalTime()
  }
  return $null
}

function Get-WorkerProcessStartUtc {
  param([object]$Process)
  try {
    return $Process.StartTime.ToUniversalTime()
  }
  catch {
    return $null
  }
}

function Get-WorkerHealth {
  param([object]$State)
  if ($null -eq $State) { return 'Stopped' }
  $propNames = @($State.PSObject.Properties | ForEach-Object { $_.Name })
  if (-not ($propNames -contains 'WorkerPid') -or $null -eq $State.WorkerPid) { return 'Stopped' }
  $workerPid = 0
  if (-not [int]::TryParse([string]$State.WorkerPid, [ref]$workerPid) -or $workerPid -le 0) { return 'Stopped' }

  $process = Get-Process -Id $workerPid -ErrorAction SilentlyContinue
  if ($null -eq $process) { return 'Stopped' }
  if ($process.ProcessName -notmatch '^powershell') { return 'Stopped' }
  $actualStart = Get-WorkerProcessStartUtc -Process $process
  if ($null -eq $actualStart) { return 'Stopped' }

  $identityVerified = $false
  $isLegacy = $false
  $hasInstance = ($propNames -contains 'WorkerInstanceId') -and -not [string]::IsNullOrWhiteSpace([string]$State.WorkerInstanceId)
  $hasStart = ($propNames -contains 'WorkerStartTimeUtc') -and -not [string]::IsNullOrWhiteSpace([string]$State.WorkerStartTimeUtc)
  if ($hasInstance -or $hasStart) {
    if (-not ($hasInstance -and $hasStart)) { return 'Stopped' }
    $recordedStart = ConvertTo-UtcDateTime ([string]$State.WorkerStartTimeUtc)
    if ($null -eq $recordedStart) { return 'Stopped' }
    if ([math]::Abs(($actualStart - $recordedStart).TotalSeconds) -gt 2.0) { return 'Stopped' }
    $identityVerified = $true
  }
  else {
    if ($propNames -contains 'StartedAt') {
      $legacyStart = ConvertTo-UtcDateTime ([string]$State.StartedAt)
      if ($null -ne $legacyStart) {
        # 旧版 StartedAt 是写入状态的时间，通常比进程启动晚几秒；要求进程先于或几乎同时启动，且间隔不超过60秒。
        $startDelta = ($legacyStart - $actualStart).TotalSeconds
        if ($startDelta -ge -2.0 -and $startDelta -le 60.0) {
          $identityVerified = $true
          $isLegacy = $true
        }
      }
    }
  }
  if (-not $identityVerified) { return 'Stopped' }
  if ($isLegacy -or -not ($propNames -contains 'HeartbeatUtc')) { return 'Legacy' }

  $heartbeat = ConvertTo-UtcDateTime ([string]$State.HeartbeatUtc)
  if ($null -eq $heartbeat) { return 'RunningStale' }
  $age = ([DateTime]::UtcNow - $heartbeat).TotalSeconds
  if ($age -gt $WorkerHeartbeatTimeoutSeconds) { return 'RunningStale' }
  return 'RunningHealthy'
}

function Test-WorkerIdentityMatches {
  param([object]$State)
  $health = Get-WorkerHealth -State $State
  return ($health -eq 'RunningHealthy' -or $health -eq 'RunningStale' -or $health -eq 'Legacy')
}

function Get-NeutralTargetWatts {
  param([double]$Cap = 18.0)
  $floor = [math]::Min($MinimumTargetWatts, $Cap)
  return [math]::Max($floor, [math]::Min($Cap, 15.5))
}

function Get-DynamicTarget {
  param(
    [AllowNull()][object]$ChargePercent,
    [AllowNull()][object]$CpuLoad,
    [double]$Cap = 18.0,
    [bool]$AutoAdjust = $true,
    [string]$DataQuality = 'Normal'
  )
  if (-not $AutoAdjust) { return $Cap }
  if ([string]::IsNullOrWhiteSpace($DataQuality)) { $DataQuality = 'Normal' }
  if ($DataQuality -ne 'Normal') { return Get-NeutralTargetWatts -Cap $Cap }
  if ($null -eq $ChargePercent -or $null -eq $CpuLoad) { return Get-NeutralTargetWatts -Cap $Cap }
  try {
    $chargeValue = [double]$ChargePercent
    $loadValue = [double]$CpuLoad
  }
  catch {
    return Get-NeutralTargetWatts -Cap $Cap
  }
  if ([double]::IsNaN($chargeValue) -or [double]::IsInfinity($chargeValue) -or
      [double]::IsNaN($loadValue) -or [double]::IsInfinity($loadValue)) {
    return Get-NeutralTargetWatts -Cap $Cap
  }

  [double]$target = [math]::Min(16.5, $Cap)
  if ($chargeValue -lt 15) {
    $target = [math]::Min(12.0, $Cap)
    if ($loadValue -ge 70) { $target = [math]::Min(13.0, $Cap) }
  }
  elseif ($chargeValue -lt 30) {
    $target = [math]::Min(14.0, $Cap)
    if ($loadValue -ge 70) { $target = [math]::Min(15.0, $Cap) }
    elseif ($loadValue -le 20) { $target = [math]::Min(13.0, $Cap) }
  }
  elseif ($chargeValue -lt 60) {
    $target = [math]::Min(15.5, $Cap)
    if ($loadValue -ge 70) { $target = $Cap }
    elseif ($loadValue -le 20) { $target = [math]::Min(14.5, $Cap) }
  }
  else {
    if ($loadValue -ge 70) { $target = $Cap }
    elseif ($loadValue -le 20) { $target = [math]::Min(15.5, $Cap) }
  }
  $floor = [math]::Min($MinimumTargetWatts, $Cap)
  return [math]::Max($floor, [math]::Min($Cap, $target))
}

function Get-CachedDynamicTarget {
  param(
    [Parameter(Mandatory = $true)][hashtable]$Cache,
    [Parameter(Mandatory = $true)][object]$Reading,
    [double]$Cap = 18.0,
    [bool]$AutoAdjust = $true
  )
  $inv = [System.Globalization.CultureInfo]::InvariantCulture
  $quality = Get-SensorReadingDataQuality -Reading $Reading
  $chargeKnown = Test-SensorReadingKnown -Reading $Reading -Name 'ChargePercent'
  $loadKnown = Test-SensorReadingKnown -Reading $Reading -Name 'CpuLoad'
  $chargeValue = Get-SensorReadingPropertyValue -Object $Reading -Name 'ChargePercent'
  $loadValue = Get-SensorReadingPropertyValue -Object $Reading -Name 'CpuLoad'
  $chargeKey = 'unknown'
  $loadKey = 'unknown'
  if ($chargeKnown -and $null -ne $chargeValue) {
    try { $chargeKey = ([double]$chargeValue).ToString('0.##', $inv) } catch { $chargeKey = 'unknown' }
  }
  if ($loadKnown -and $null -ne $loadValue) {
    try { $loadKey = ([double]$loadValue).ToString('0.##', $inv) } catch { $loadKey = 'unknown' }
  }
  $capText = ([double]$Cap).ToString('R', $inv)
  $autoText = if ($AutoAdjust) { '1' } else { '0' }
  $key = '{0}|{1}|{2}|{3}|{4}' -f $quality, $chargeKey, $loadKey, $capText, $autoText
  if ($Cache.ContainsKey('Key') -and [string]$Cache['Key'] -eq $key) {
    return [double]$Cache['Value']
  }
  $chargeArg = if ($chargeKnown) { $chargeValue } else { $null }
  $loadArg = if ($loadKnown) { $loadValue } else { $null }
  $value = Get-DynamicTarget -ChargePercent $chargeArg -CpuLoad $loadArg -Cap ([double]$Cap) -AutoAdjust ([bool]$AutoAdjust) -DataQuality $quality
  $Cache['Key'] = $key
  $Cache['Value'] = $value
  return [double]$value
}

function Set-OptionalPowerValue {
  param(
    [string]$SchemeGuid,
    [string]$SettingGuid,
    [int]$Value,
    [string]$Label
  )
  $failed = $false
  foreach ($command in @('/setacvalueindex', '/setdcvalueindex')) {
    & powercfg $command $SchemeGuid SUB_PROCESSOR $SettingGuid $Value 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) { $failed = $true }
  }
  if ($failed -and -not $script:WarnedSettings.ContainsKey($Label)) {
    $script:WarnedSettings[$Label] = $true
    Write-Log "$Label 设置未被系统接受；继续使用处理器最大状态进行功耗控制。"
  }
}

function Set-SaverCpuLimit {
  param(
    [string]$SaverGuid,
    [int]$MaxCpu
  )
  # 稳定运行中只更新 CPU 最大状态，避免重复写入最小状态、睿频、EPP 和 setactive。
  foreach ($command in @('/setacvalueindex', '/setdcvalueindex')) {
    & powercfg $command $SaverGuid SUB_PROCESSOR PROCTHROTTLEMAX $MaxCpu | Out-Null
    if ($LASTEXITCODE -ne 0) { throw '设置 CPU 最大状态失败。' }
  }
}

function Set-SaverSettings {
  param(
    [string]$SaverGuid,
    [int]$MaxCpu
  )
  # 纯手动模式下同时设置AC/DC，确保插电时执行-On也能生效。
  Set-SaverCpuLimit -SaverGuid $SaverGuid -MaxCpu $MaxCpu
  foreach ($command in @('/setacvalueindex', '/setdcvalueindex')) {
    & powercfg $command $SaverGuid SUB_PROCESSOR PROCTHROTTLEMIN 5 | Out-Null
  }
  # 显式GUID可兼容未注册PERFBOOSTMODE/PERFEPP别名的系统。
  Set-OptionalPowerValue -SchemeGuid $SaverGuid -SettingGuid $BoostGuid -Value 0 -Label '关闭睿频'
  Set-OptionalPowerValue -SchemeGuid $SaverGuid -SettingGuid $EppGuid -Value $EppValue -Label 'EPP能效偏好'
}

function Set-SaverCpu {
  param(
    [string]$SaverGuid,
    [int]$MaxCpu
  )
  Set-SaverSettings -SaverGuid $SaverGuid -MaxCpu $MaxCpu
  Set-ActiveScheme -Guid $SaverGuid
}

function New-SaverScheme {
  param([string]$BaseGuid)
  $text = (& powercfg /duplicatescheme $BaseGuid) -join "`n"
  $match = [regex]::Match($text, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')
  if (-not $match.Success) { throw "创建省电电源方案失败：$text" }
  return $match.Value.ToLowerInvariant()
}

function Rename-SaverScheme {
  param([string]$SaverGuid)
  & powercfg /changename $SaverGuid $PlanName '可调软上限，按设置、电量与负载动态分配CPU资源' | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "命名省电电源方案失败：$SaverGuid" }
}

function New-PowerSavingSetup {
  param(
    [string]$WorkerInstanceId,
    [int]$InitialCpuMax = $InitialMaxCpu
  )
  if ($InitialCpuMax -lt $MinimumMaxCpu -or $InitialCpuMax -gt $MaximumMaxCpu) { $InitialCpuMax = $InitialMaxCpu }
  $original = Get-ActiveSchemeGuid
  $transaction = New-PowerTransaction -OriginalGuid $original -WorkerInstanceId $WorkerInstanceId -Stage 'Preparing'
  Save-Transaction -Transaction $transaction

  $saverGuid = [string](New-SaverScheme -BaseGuid $original)
  if ([string]::IsNullOrWhiteSpace($saverGuid)) {
    throw '创建省电电源方案失败：未返回方案GUID。'
  }
  $transaction.SaverSchemeGuid = $saverGuid
  $transaction.Stage = 'Created'
  Save-Transaction -Transaction $transaction

  Rename-SaverScheme -SaverGuid $saverGuid
  Set-SaverSettings -SaverGuid $saverGuid -MaxCpu $InitialCpuMax

  $transaction.Stage = 'Activating'
  Save-Transaction -Transaction $transaction
  Set-ActiveScheme -Guid $saverGuid
  $activeNow = Get-ActiveSchemeGuid
  if ($activeNow -ne $saverGuid) {
    throw "激活省电方案后校验失败：期望 $saverGuid，实际 $activeNow"
  }

  return [pscustomobject]@{
    OriginalSchemeGuid = $original
    SaverSchemeGuid = $saverGuid
    Transaction = $transaction
  }
}

function Get-StatusCacheKey {
  param([string]$Path)
  try { return [System.IO.Path]::GetFullPath($Path) }
  catch { return [string]$Path }
}

function Write-IdleStatus {
  param([string]$Reason)
  $cacheKey = Get-StatusCacheKey -Path $StatusPath
  if ($script:LastRunningStatusBodies.ContainsKey($cacheKey)) {
    [void]$script:LastRunningStatusBodies.Remove($cacheKey)
  }
  try {
    if (-not (Initialize-Files)) { return }
    $text = "状态：未运行`r`n原因：$Reason`r`n更新时间：$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
    Write-AtomicTextFile -Path $StatusPath -Content $text
  }
  catch { }
}

function Write-RunningStatus {
  param(
    [object]$Reading,
    [double]$AverageWatts,
    [double]$TargetWatts,
    [double]$Cap,
    [bool]$AutoAdjust,
    [int]$CurrentMax,
    [int]$RecentSamples = -1,
    [bool]$BasePowerExceedsLimit = $false,
    [string]$LinkageMode = 'Manual',
    [string]$LinkagePhase = 'Manual',
    [string]$LinkageWaitReason = ''
  )
  $inv = [System.Globalization.CultureInfo]::InvariantCulture
  $quality = Get-SensorReadingDataQuality -Reading $Reading
  $qualityText = Get-SensorQualityText -Quality $quality
  $dischargeKnown = Test-SensorReadingKnown -Reading $Reading -Name 'DischargeWatts'
  $remainingKnown = Test-SensorReadingKnown -Reading $Reading -Name 'RemainingWh'
  $chargeKnown = Test-SensorReadingKnown -Reading $Reading -Name 'ChargePercent'
  $cpuKnown = Test-SensorReadingKnown -Reading $Reading -Name 'CpuLoad'
  $powerKnown = Test-SensorReadingKnown -Reading $Reading -Name 'PowerOnline'
  $powerText = if ($quality -eq 'NoBattery') { '无电池' }
    elseif ($powerKnown) { if ([bool](Get-SensorReadingPropertyValue -Object $Reading -Name 'PowerOnline')) { '插电' } else { '电池' } }
    else { '未知' }

  $dischargeText = if ($dischargeKnown -and $null -ne (Get-SensorReadingPropertyValue -Object $Reading -Name 'DischargeWatts')) {
    ([double](Get-SensorReadingPropertyValue -Object $Reading -Name 'DischargeWatts')).ToString('0.#', $inv) + ' W'
  } else { '未知' }
  $hasAverage = if ($RecentSamples -ge 0) { $RecentSamples -gt 0 } else { $AverageWatts -gt 0.0 }
  $averageText = if ($hasAverage) { ([double]$AverageWatts).ToString('N1', $inv) + ' W' } else { '暂无' }
  $cpuText = if ($cpuKnown -and $null -ne (Get-SensorReadingPropertyValue -Object $Reading -Name 'CpuLoad')) {
    ([double](Get-SensorReadingPropertyValue -Object $Reading -Name 'CpuLoad')).ToString('0.#', $inv) + '%'
  } else { '未知' }
  $chargeText = if ($chargeKnown -and $null -ne (Get-SensorReadingPropertyValue -Object $Reading -Name 'ChargePercent')) {
    ([double](Get-SensorReadingPropertyValue -Object $Reading -Name 'ChargePercent')).ToString('0.#', $inv) + '%'
  } else { '未知' }
  $remainingText = if ($remainingKnown -and $null -ne (Get-SensorReadingPropertyValue -Object $Reading -Name 'RemainingWh')) {
    ([double](Get-SensorReadingPropertyValue -Object $Reading -Name 'RemainingWh')).ToString('0.#', $inv) + ' Wh'
  } else { '未知' }
  $batteryText = if ($chargeKnown -and $remainingKnown) { "$chargeText（约 $remainingText）" }
    else { "$chargeText（剩余容量 $remainingText）" }

  $estimate = '无法估算'
  if ($hasAverage -and $remainingKnown -and [double]$AverageWatts -gt 0.5 -and $null -ne (Get-SensorReadingPropertyValue -Object $Reading -Name 'RemainingWh')) {
    $remainingValue = [double](Get-SensorReadingPropertyValue -Object $Reading -Name 'RemainingWh')
    if ($remainingValue -ge 0) { $estimate = ($remainingValue / [double]$AverageWatts).ToString('N1', $inv) + ' 小时' }
  }
  $modeText = if ($AutoAdjust) { "开启（上限 $($Cap.ToString('0.#', $inv)) W）" } else { "关闭（固定目标 $($Cap.ToString('0.#', $inv)) W）" }
  $lines = New-Object 'System.Collections.Generic.List[string]'
  $lines.Add('状态：运行中')
  $lines.Add('控制：仅命令开关（无自动启停）')
  $lines.Add("运行模式：$(Get-LinkageModeLabel -Mode $LinkageMode)")
  if ($LinkagePhase -eq 'WaitingStable') {
    $waitReasonText = if ([string]::IsNullOrWhiteSpace($LinkageWaitReason)) { '等待显卡、显示参数和电源方案稳定' } else { $LinkageWaitReason }
    $lines.Add("联动状态：等待稳定（$waitReasonText）")
  }
  elseif ($LinkageMode -eq 'Toolbox' -and $LinkagePhase -eq 'Active') {
    $lines.Add('联动状态：反馈控制中（外部切走方案时让出）')
  }
  $lines.Add("自动调节：$modeText")
  $lines.Add("数据质量：$qualityText")
  $lines.Add("供电状态：$powerText（仅显示）")
  $lines.Add("当前放电功率：$dischargeText")
  $lines.Add("30秒平均功率：$averageText")
  $lines.Add("当前目标：$($TargetWatts.ToString('N1', $inv)) W（软上限 $($Cap.ToString('0.#', $inv)) W）")
  $lines.Add("CPU最大状态：$CurrentMax%（睿频关闭，EPP $EppValue）")
  if ($BasePowerExceedsLimit) {
    $lines.Add("基础功耗：已超过软上限（CPU 已处于安全下限 $MinimumMaxCpu%）")
  }
  $lines.Add("CPU负载：$cpuText")
  $lines.Add("剩余电量：$batteryText")
  $lines.Add("按平均功率估算续航：$estimate")
  if ($quality -ne 'Normal') {
    $detailText = Get-SensorMissingFieldsDisplayText -Reading $Reading
    if (-not [string]::IsNullOrWhiteSpace($detailText)) { $lines.Add("数据说明：$detailText") }
  }
  $body = $lines -join "`r`n"
  $cacheKey = Get-StatusCacheKey -Path $StatusPath
  if ($script:LastRunningStatusBodies.ContainsKey($cacheKey) -and
      [string]$script:LastRunningStatusBodies[$cacheKey] -eq $body -and
      (Test-Path -LiteralPath $StatusPath)) {
    return $false
  }
  $text = $body + "`r`n更新时间：$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
  try {
    if (Initialize-Files) {
      Write-AtomicTextFile -Path $StatusPath -Content $text
      $script:LastRunningStatusBodies[$cacheKey] = $body
      return $true
    }
  }
  catch { }
  return $false
}

function Get-SafePropertyValue {
  param(
    [object]$Object,
    [string]$Name,
    [string]$Default = ''
  )
  if ($null -eq $Object) { return $Default }
  $prop = $Object.PSObject.Properties[$Name]
  if ($null -eq $prop -or $null -eq $prop.Value) { return $Default }
  return [string]$prop.Value
}

function Restore-PowerSaving {
  param([string]$Reason)

  $transaction = Read-Transaction
  $stateFileExists = Test-Path -LiteralPath $StatePath
  $state = Read-State
  if ($stateFileExists -and $null -eq $state -and $null -eq $transaction) {
    throw "运行状态文件损坏且没有电源方案事务记录，无法安全恢复：$StatePath"
  }
  if ($null -eq $transaction -and $null -eq $state) {
    Remove-Item -LiteralPath $StopPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $LinkageRearmPath -Force -ErrorAction SilentlyContinue
    try { Write-IdleStatus -Reason $Reason } catch { }
    return
  }

  if ($null -eq $transaction) {
    $originalGuid = Get-SafePropertyValue -Object $state -Name 'OriginalSchemeGuid'
    $saverGuid = Get-SafePropertyValue -Object $state -Name 'SaverSchemeGuid'
    if ([string]::IsNullOrWhiteSpace($originalGuid) -and [string]::IsNullOrWhiteSpace($saverGuid)) {
      throw "运行状态缺少恢复所需的电源方案标识，无法安全恢复：$StatePath"
    }
    $transactionId = Get-SafePropertyValue -Object $state -Name 'TransactionId'
    $workerInstanceId = Get-SafePropertyValue -Object $state -Name 'WorkerInstanceId'
    $transaction = New-PowerTransaction -OriginalGuid $originalGuid -SaverGuid $saverGuid -WorkerInstanceId $workerInstanceId -TransactionId $transactionId -Stage 'Active'
  }
  $transaction = Complete-TransactionObject -Transaction $transaction -State $state
  if ([string]::IsNullOrWhiteSpace([string]$transaction.OriginalSchemeGuid) -and [string]::IsNullOrWhiteSpace([string]$transaction.SaverSchemeGuid)) {
    throw "电源方案事务缺少恢复所需的方案标识，无法安全恢复：$TransactionPath"
  }

  $transaction.Stage = 'Restoring'
  $transaction.Attempts = [int]$transaction.Attempts + 1
  $transaction.LastError = ''
  Save-Transaction -Transaction $transaction
  # 事务已落盘，先移除运行状态，避免恢复失败或重试期间托盘显示陈旧运行信息。
  Remove-Item -LiteralPath $StatePath -Force -ErrorAction SilentlyContinue

  try {
    $originalGuid = [string]$transaction.OriginalSchemeGuid
    $saverGuid = [string]$transaction.SaverSchemeGuid
    $planName = [string]$transaction.PlanName
    if ([string]::IsNullOrWhiteSpace($planName)) { $planName = $PlanName }

    $active = (Get-ActiveSchemeGuid).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($saverGuid)) {
      # 极端窗口：创建事务存在但尚未记录省电方案GUID，按固定方案名清理本程序留下的孤立方案。
      $orphanGuids = New-Object 'System.Collections.Generic.List[string]'
      foreach ($candidate in @(Get-SchemeGuidsByName -Name $planName)) {
        $normalized = ([string]$candidate).ToLowerInvariant()
        if (-not [string]::IsNullOrWhiteSpace($normalized) -and $normalized -ne ([string]$originalGuid).ToLowerInvariant()) {
          $orphanGuids.Add($normalized)
        }
      }
      if ($orphanGuids.Count -gt 0) {
        if ($orphanGuids.Contains($active)) {
          $restoreMode = Restore-ActiveSchemeAfterSaver -OriginalGuid $originalGuid -AvoidGuid $active
          if ($restoreMode -eq 'Balanced') {
            try { Write-Log "原电源方案已不存在，已回退到系统平衡方案：$originalGuid" } catch { }
          }
          $active = (Get-ActiveSchemeGuid).ToLowerInvariant()
        }
        foreach ($orphanGuid in $orphanGuids) {
          if (Test-SchemeExists -Guid $orphanGuid) {
            if ((Get-ActiveSchemeGuid).ToLowerInvariant() -eq $orphanGuid) {
              throw "孤立省电方案仍是活动方案，拒绝删除：$orphanGuid"
            }
            Remove-PowerScheme -Guid $orphanGuid
          }
          if (Test-SchemeExists -Guid $orphanGuid) {
            throw "删除孤立省电方案失败：$orphanGuid"
          }
        }
      }
    }
    else {
      if ($active -eq $saverGuid.ToLowerInvariant()) {
        $restoreMode = Restore-ActiveSchemeAfterSaver -OriginalGuid $originalGuid -AvoidGuid $active
        if ($restoreMode -eq 'Balanced') {
          try { Write-Log "原电源方案已不存在，已回退到系统平衡方案：$originalGuid" } catch { }
        }
        $active = (Get-ActiveSchemeGuid).ToLowerInvariant()
        if ($active -eq $saverGuid.ToLowerInvariant()) {
          throw "恢复后当前仍在使用省电方案：$saverGuid"
        }
      }
      if (Test-SchemeExists -Guid $saverGuid) {
        if ((Get-ActiveSchemeGuid).ToLowerInvariant() -eq $saverGuid.ToLowerInvariant()) {
          throw "省电方案仍是活动方案，拒绝删除：$saverGuid"
        }
        Remove-PowerScheme -Guid $saverGuid
        if (Test-SchemeExists -Guid $saverGuid) {
          throw "删除省电方案失败：$saverGuid"
        }
      }
    }

    Remove-Item -LiteralPath $TransactionPath -Force -ErrorAction Stop
    Remove-Item -LiteralPath $StopPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $LinkageRearmPath -Force -ErrorAction SilentlyContinue
    try { Write-IdleStatus -Reason $Reason } catch { }
    try { Write-Log "已恢复电源方案（事务 $($transaction.TransactionId)，第 $($transaction.Attempts) 次尝试）：$Reason" } catch { }
  }
  catch {
    $restoreError = $_.Exception.Message
    try {
      $transaction.Stage = 'RestorePending'
      $transaction.LastError = $restoreError
      Save-Transaction -Transaction $transaction
    }
    catch {
      $restoreError = $restoreError + '；写入待恢复记录也失败：' + $_.Exception.Message
    }
    try { Write-Log "恢复电源方案失败：$restoreError" } catch { }
    throw "恢复电源方案失败：$restoreError。已保留待恢复记录，请稍后执行 -Off 或重新执行 -On 重试。"
  }
}

function Invoke-SelfElevation {
  param([string]$Mode)
  $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -$Mode"
  # 不等待提权进程：管理员进程会常驻后台 worker，等待它退出会导致命令行调用一直阻塞。
  try {
    Start-Process -FilePath $PowerShellExe -Verb RunAs -ArgumentList $arguments | Out-Null
  }
  catch {
    $action = if ($Mode -eq 'On') { '开启' } else { '关闭' }
    throw ('需要管理员权限才能' + $action + '省电，但提权请求未获批准或启动失败：' + $_.Exception.Message)
  }
}

function Wait-ElevatedEnableResult {
  $deadline = (Get-Date).AddSeconds($WorkerStartupTimeoutSeconds + 10)
  while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 500
    $state = Read-State
    if ((Get-WorkerHealth -State $state) -eq 'RunningHealthy') { return $state }
  }
  throw '动态省电启动失败：等待后台worker启动握手超时，请查看日志。'
}

function Wait-ElevatedDisableResult {
  $deadline = (Get-Date).AddSeconds($WorkerStopWaitSeconds + 20)
  while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 500
    $stateLeft = Test-Path -LiteralPath $StatePath
    $transactionLeft = Test-Path -LiteralPath $TransactionPath
    if (-not $stateLeft -and -not $transactionLeft -and (Test-NamedMutexHeld -Name $WorkerMutexName) -ne $true) { return }
  }
  throw '动态省电关闭失败：等待电源方案恢复超时，请查看日志后重试 -Off。'
}

function Enable-PowerSaving {
  Initialize-Files
  if (-not (Test-IsAdministrator)) {
    Invoke-SelfElevation -Mode 'On'
    $state = Wait-ElevatedEnableResult
    Write-Output ("动态省电已手动启动，软上限" + $state.MaximumTargetWatts + "W；只有执行-Off才会停止。")
    return
  }

  $controlLock = Enter-NamedMutex -Name $ControlMutexName -TimeoutSeconds $ControlMutexTimeoutSeconds
  if ($null -eq $controlLock) {
    throw '另一个省电控制命令正在执行，请稍后重试。'
  }
  try {
    if ($controlLock.Abandoned) {
      Write-Log '检测到上次控制命令异常退出留下的互斥锁，已接管。'
    }

    $stateFileExists = Test-Path -LiteralPath $StatePath
    $state = Read-State
    $transaction = Read-Transaction
    if ($stateFileExists -and $null -eq $state -and $null -eq $transaction) {
      throw "运行状态文件损坏且没有电源方案事务记录，无法安全判断电源方案状态，请检查后重试。"
    }
    $health = Get-WorkerHealth -State $state
    $workerMutexHeld = Test-NamedMutexHeld -Name $WorkerMutexName
    $linkage = Get-CurrentLinkageSettings

    if ($health -eq 'RunningHealthy' -or $health -eq 'Legacy') {
      if ($linkage.Mode -eq $script:LinkageModeToolbox) {
        try {
          Write-AtomicTextFile -Path $LinkageRearmPath -Content (([DateTime]::UtcNow).ToString('o'))
        }
        catch {
          throw "无法写入重新联动请求，未重新开始等待：$($_.Exception.Message)"
        }
        Write-Log '收到手动-On命令：联动模式正在运行，已写入重新联动请求。'
        Write-Output '工具箱联动正在运行，已请求重新等待环境稳定。'
        return
      }
      Write-Output '动态省电已经在运行。'
      return
    }
    if ($health -eq 'RunningStale') {
      throw '检测到后台worker心跳异常但进程仍在运行，请先执行 -Off 关闭后再重新开启。'
    }
    if ($workerMutexHeld -eq $true) {
      throw '检测到已有后台worker正在运行但状态不可用，请先执行 -Off 关闭后再重新开启。'
    }

    if ($null -ne $state -or $null -ne $transaction) {
      Restore-PowerSaving -Reason '清理上次异常退出的事务'
    }
    Remove-Item -LiteralPath $StopPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $LinkageRearmPath -Force -ErrorAction SilentlyContinue

    $control = Read-ControlSettings
    $arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`" -Worker"
    $workerProcess = Start-Process -FilePath $PowerShellExe -WindowStyle Hidden -ArgumentList $arguments -PassThru
    if ($null -eq $workerProcess) {
      throw '无法启动后台worker进程。'
    }
    Write-Log "收到手动-On命令，启动动态省电后台worker（不检测供电模式，运行模式=$(Get-LinkageModeLabel -Mode $linkage.Mode)），上限$($control.MaximumTargetWatts)W，自动调节=$($control.AutoAdjust)。"

    $deadline = (Get-Date).AddSeconds($WorkerStartupTimeoutSeconds)
    $started = $false
    while ((Get-Date) -lt $deadline) {
      Start-Sleep -Milliseconds 250
      $workerProcess.Refresh()
      if ($workerProcess.HasExited) { break }
      $freshState = Read-State
      $freshHealth = Get-WorkerHealth -State $freshState
      if ($freshHealth -eq 'RunningHealthy' -and $null -ne $freshState -and [int]$freshState.WorkerPid -eq [int]$workerProcess.Id) {
        $started = $true
        break
      }
    }

    if (-not $started) {
      $workerProcess.Refresh()
      $reason = if ($workerProcess.HasExited) { '后台worker进程提前退出' } else { '等待后台worker启动握手超时' }
      Write-Log "手动-On启动失败：$reason。"
      throw "动态省电启动失败：$reason，请查看日志。"
    }

    Write-Output "动态省电已手动启动，软上限$($control.MaximumTargetWatts)W；只有执行-Off才会停止。"
  }
  finally {
    Exit-NamedMutex $controlLock
  }
}

function Disable-PowerSaving {
  Initialize-Files
  if (-not (Test-IsAdministrator)) {
    Invoke-SelfElevation -Mode 'Off'
    Wait-ElevatedDisableResult
    Write-Output '动态省电已关闭，已恢复原电源方案。'
    return
  }

  $controlLock = Enter-NamedMutex -Name $ControlMutexName -TimeoutSeconds $ControlMutexTimeoutSeconds
  if ($null -eq $controlLock) {
    throw '另一个省电控制命令正在执行，请稍后重试。'
  }
  try {
    if ($controlLock.Abandoned) {
      Write-Log '检测到上次控制命令异常退出留下的互斥锁，已接管。'
    }
    Remove-Item -LiteralPath $LinkageRearmPath -Force -ErrorAction SilentlyContinue

    $stateFileExists = Test-Path -LiteralPath $StatePath
    $state = Read-State
    $transaction = Read-Transaction
    if ($stateFileExists -and $null -eq $state -and $null -eq $transaction) {
      throw "运行状态文件损坏且没有电源方案事务记录，无法安全判断电源方案状态，请检查后重试。"
    }
    $health = Get-WorkerHealth -State $state
    $workerMutexHeld = Test-NamedMutexHeld -Name $WorkerMutexName
    $wasRunning = ($health -eq 'RunningHealthy' -or $health -eq 'RunningStale' -or $health -eq 'Legacy') -or ($workerMutexHeld -eq $true)

    if ($wasRunning) {
      try {
        Write-AtomicTextFile -Path $StopPath -Content 'stop'
      }
      catch {
        $stopError = $_.Exception.Message
        Write-Log "写入停止请求失败：$stopError"
        throw "无法写入停止请求，未执行电源方案恢复：$stopError"
      }
      $deadline = (Get-Date).AddSeconds($WorkerStopWaitSeconds)
      while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 250
        $currentState = Read-State
        $currentHealth = Get-WorkerHealth -State $currentState
        $currentMutexHeld = Test-NamedMutexHeld -Name $WorkerMutexName
        if ($currentHealth -eq 'Stopped' -and $currentMutexHeld -ne $true) { break }
      }

      $currentState = Read-State
      $currentHealth = Get-WorkerHealth -State $currentState
      $currentMutexHeld = Test-NamedMutexHeld -Name $WorkerMutexName
      # 恢复流程会先移除运行状态；如果 worker 在恢复中卡住，使用开始-Off时保存的身份信息仍可安全确认进程。
      $identityState = $currentState
      if ($null -eq $identityState -and $null -ne $state) { $identityState = $state }
      $identityMatches = ($null -ne $identityState) -and (Test-WorkerIdentityMatches -State $identityState)
      $stillRunningByHealth = ($currentHealth -eq 'RunningHealthy' -or $currentHealth -eq 'RunningStale' -or $currentHealth -eq 'Legacy')
      if ($stillRunningByHealth -or ($currentMutexHeld -eq $true -and $identityMatches)) {
        if ($identityMatches) {
          Write-Log "后台worker未在等待时间内退出，强制结束已确认身份的进程 PID=$($identityState.WorkerPid)。"
          Stop-Process -Id ([int]$identityState.WorkerPid) -Force -ErrorAction SilentlyContinue
          $exitDeadline = (Get-Date).AddSeconds(3)
          while ((Get-Date) -lt $exitDeadline) {
            Start-Sleep -Milliseconds 150
            if ((Get-WorkerHealth -State $identityState) -eq 'Stopped') { break }
          }
          $releaseDeadline = (Get-Date).AddSeconds(3)
          while ((Get-Date) -lt $releaseDeadline) {
            if ((Test-NamedMutexHeld -Name $WorkerMutexName) -ne $true) { break }
            Start-Sleep -Milliseconds 100
          }
        }
      }
      elseif ($currentMutexHeld -eq $true) {
        Write-Log '检测到后台worker互斥锁仍被占用，但无法确认进程身份，未强制结束进程。'
      }
    }

    if ((Test-NamedMutexHeld -Name $WorkerMutexName) -eq $true) {
      throw '后台worker仍占用运行锁，无法安全执行电源方案恢复；请稍后重试。'
    }

    $remainingState = Read-State
    $remainingTransaction = Read-Transaction
    if ($null -ne $remainingState -or $null -ne $remainingTransaction) {
      Restore-PowerSaving -Reason '执行-Off关闭'
    }
    else {
      Remove-Item -LiteralPath $StopPath -Force -ErrorAction SilentlyContinue
      Remove-Item -LiteralPath $LinkageRearmPath -Force -ErrorAction SilentlyContinue
      try { Write-IdleStatus -Reason '执行-Off关闭' } catch { }
    }

    Write-Log '已执行-Off，停止动态省电并恢复原电源方案。'
    if ($wasRunning) {
      Send-NotificationRequest -Title '动态省电已关闭' -Message '已恢复原电源方案。' -QueueDir $NotificationQueueDir
    }
    Write-Output '动态省电已关闭，已恢复原电源方案。'
  }
  finally {
    Exit-NamedMutex $controlLock
  }
}

function Start-Worker {
  if (-not (Test-IsAdministrator)) { throw '后台worker需要管理员权限。' }
  Initialize-Files
  $workerLock = Enter-NamedMutex -Name $WorkerMutexName -TimeoutSeconds 0
  if ($null -eq $workerLock) {
    Write-Log '已有后台worker运行，忽略重复启动请求。'
    return
  }
  try {
    if ($workerLock.Abandoned) {
      Write-Log '检测到上次后台worker异常退出留下的互斥锁，已接管并继续启动。'
    }

    $existingFileExists = Test-Path -LiteralPath $StatePath
    $existing = Read-State
    $existingTransaction = Read-Transaction
    if ($null -ne $existingTransaction) {
      Write-Log '检测到未完成的电源方案事务，拒绝直接启动worker；请通过 -On 或 -Off 执行恢复。'
      return
    }
    if ($existingFileExists -and $null -eq $existing) {
      Write-Log '检测到损坏的运行状态文件且没有事务记录，拒绝直接启动worker；请检查后通过 -On 或 -Off 处理。'
      return
    }
    $existingHealth = Get-WorkerHealth -State $existing
    if ($existingHealth -eq 'RunningHealthy' -or $existingHealth -eq 'RunningStale' -or $existingHealth -eq 'Legacy') {
      Write-Log '检测到已有后台worker运行，忽略重复启动请求。'
      return
    }
    if ($null -ne $existing) {
      Write-Log '检测到残留运行状态但不是有效worker，拒绝直接覆盖状态；请通过 -On 执行清理恢复。'
      return
    }

    $sensorState = New-SensorQualityState
    $reading = Get-ManagedBatteryReading -SensorState $sensorState -Reading (Get-BatteryReading) -NowUtc ([DateTime]::UtcNow)

    $control = Read-ControlSettings
    $linkage = Get-CurrentLinkageSettings
    $linkageMode = [string]$linkage.Mode
    $cap = [double]$control.MaximumTargetWatts
    $autoAdjust = [bool]$control.AutoAdjust
    $algorithmState = New-ControlAlgorithmState
    $target = [double](Update-ControlTargetState -State $algorithmState -ChargePercent $reading.ChargePercent -CpuLoad $reading.CpuLoad -Cap $cap -AutoAdjust $autoAdjust -DataQuality ([string]$reading.DataQuality))

    $initialCpuMax = [int]$InitialMaxCpu
    $startupCapReused = $false
    $pendingStartupMemory = $null
    $pendingStartupWaitStarted = $false
    $controlMemory = Read-ControlAlgorithmMemory -Path $ControlMemoryPath
    if ($autoAdjust -and $null -ne $controlMemory) {
      if ($reading.DataQuality -eq 'Normal') {
        $memoryCheck = Test-ControlMemoryReusable -Memory $controlMemory -Cap $cap -Target $target -AutoAdjust $autoAdjust -NowUtc ([DateTime]::UtcNow)
        if ([bool]$memoryCheck.Reusable) {
          $initialCpuMax = [int]$memoryCheck.CpuMax
          $startupCapReused = $true
        }
        else {
          try { Write-Log ("未复用稳定 CPU 上限：{0}。" -f $memoryCheck.Reason) } catch { }
        }
      }
      else {
        # 启动时传感器非正常，先保持默认上限；等恢复正常并完成稳定等待后再按条件复用。
        $pendingStartupMemory = $controlMemory
      }
    }
    $algorithmState.StartupCapReused = $startupCapReused
    $algorithmState.LastCpuBefore = $initialCpuMax
    $algorithmState.LastCpuAfter = $initialCpuMax

    $workerInstanceId = [guid]::NewGuid().ToString('N')
    Clear-NotificationQueue -QueueDir $NotificationQueueDir
    # 启动时主动移除上一轮“动态省电已关闭”等旧系统通知，避免 Toast 不可用时旧状态残留在通知中心。
    try { [void](Clear-SystemToastNotification -LogPath $LogPath) } catch { }

    try {
      $setup = New-PowerSavingSetup -WorkerInstanceId $workerInstanceId -InitialCpuMax $initialCpuMax
      $original = $setup.OriginalSchemeGuid
      $saver = $setup.SaverSchemeGuid
      $transaction = $setup.Transaction

      $workerStartUtc = [DateTime]::UtcNow
      $selfProcess = Get-Process -Id $PID -ErrorAction SilentlyContinue
      if ($null -ne $selfProcess) {
        try { $workerStartUtc = $selfProcess.StartTime.ToUniversalTime() } catch { }
      }
      $nowUtcText = [DateTime]::UtcNow.ToString('o')
      $initialApplyError = if ($control.ReadSucceeded) { '' } else { [string]$control.ErrorMessage }
      $initialErrorRevision = if ($control.ReadSucceeded) { 0 } else { [int]$control.ErrorRevision }
      $initialErrorAt = if ($control.ReadSucceeded) { '' } else { $nowUtcText }

      $linkageNowUtc = [DateTime]::UtcNow
      $linkagePhase = if ($linkageMode -eq $script:LinkageModeToolbox) { 'WaitingStable' } else { 'Manual' }
      $linkageWaitState = $null
      $linkageWaitReason = ''
      $linkageQuietUntilUtc = ''
      $linkageActiveSnapshotKey = ''
      $startupNotificationSent = $false
      if ($linkageMode -eq $script:LinkageModeToolbox) {
        $linkageBaselineSnapshot = Get-WorkerLinkageSnapshot
        $linkageWaitState = New-LinkageWaitState -Snapshot $linkageBaselineSnapshot -StartedUtc $linkageNowUtc -QuietSeconds $script:LinkageQuietSeconds -MaxWaitSeconds $script:LinkageMaxWaitSeconds
        $linkageWaitReason = '启动后等待显卡、显示参数和电源方案稳定'
        $linkageQuietUntilUtc = $linkageNowUtc.AddSeconds([double]$script:LinkageQuietSeconds).ToString('o')
      }

      $state = [pscustomobject]@{
        OriginalSchemeGuid = $original
        SaverSchemeGuid = $saver
        CurrentMax = $initialCpuMax
        TargetWatts = $target
        MaximumTargetWatts = $cap
        AutoAdjust = $autoAdjust
        LinkageMode = $linkageMode
        AppliedLinkageMode = $linkageMode
        LinkagePhase = $linkagePhase
        LinkageQuietUntilUtc = $linkageQuietUntilUtc
        LinkageWaitReason = $linkageWaitReason
        LinkageTimeout = $false
        DataQuality = [string]$reading.DataQuality
        DataQualityText = [string]$reading.DataQualityText
        DataQualitySuffix = [string]$reading.DataQualitySuffix
        PowerOnlineKnown = [bool]$reading.PowerOnlineKnown
        PowerOnline = if ($reading.PowerOnlineKnown) { [bool]$reading.PowerOnline } else { $null }
        AlgorithmVersion = 2
        ChargeBand = [string]$algorithmState.ChargeBand
        LoadBand = [string]$algorithmState.LoadBand
        RecoveryStreak = 0
        StableStreak = 0
        FloorOverStreak = 0
        BasePowerExceedsLimit = $false
        BasePowerExceededAtUtc = ''
        BasePowerAverageWatts = $null
        StabilizeUntilUtc = ''
        DisturbanceReason = ''
        StartupCapReused = $startupCapReused
        LastAlgorithmAction = 'Startup'
        AppliedConfigSchemaVersion = [int]$control.SchemaVersion
        AppliedConfigRevision = [int]$control.Revision
        ConfigAppliedAtUtc = $nowUtcText
        ConfigApplyError = $initialApplyError
        ConfigApplyErrorRevision = $initialErrorRevision
        ConfigApplyErrorAtUtc = $initialErrorAt
        TransactionId = [string]$transaction.TransactionId
        WorkerInstanceId = $workerInstanceId
        WorkerPid = $PID
        WorkerStartTimeUtc = $workerStartUtc.ToString('o')
        HeartbeatUtc = [DateTime]::UtcNow.ToString('o')
        StartedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
      }
      Save-State -State $state
      $transaction.Stage = 'Active'
      Save-Transaction -Transaction $transaction

      Initialize-TrayIcon
      $trayLastLaunchUtc = [DateTime]::UtcNow
      if ($linkageMode -eq $script:LinkageModeToolbox) {
        Write-Log "动态省电已启动（运行模式=工具箱联动）：关闭睿频，EPP $EppValue，CPU初始上限 $initialCpuMax%，软上限$($cap)W，自动调节=$autoAdjust。先等待环境稳定再进入反馈控制。"
      }
      else {
        Write-Log "动态省电已生效：关闭睿频，EPP $EppValue，CPU初始上限 $initialCpuMax%，软上限$($cap)W，自动调节=$autoAdjust。托盘调节入口已显示。"
      }
      if ($startupCapReused) {
        Write-Log "复用最近稳定 CPU 上限 $initialCpuMax%（同软上限、目标相近且在 24 小时内）。"
      }
      if ($reading.DataQuality -ne 'Normal') {
        Write-Log "启动时传感器状态：$($reading.DataQualityText)，保持 CPU 上限 $initialCpuMax%。"
      }
      if ($linkageMode -ne $script:LinkageModeToolbox) {
        Send-NotificationRequest -Title '动态省电已开启' -Message "睿频已关闭，当前目标约 $($target.ToString('N1', [System.Globalization.CultureInfo]::InvariantCulture))W，软上限$($cap.ToString('0.#', [System.Globalization.CultureInfo]::InvariantCulture))W。" -QueueDir $NotificationQueueDir
        $startupNotificationSent = $true
      }
    }
    catch {
      $setupError = $_.Exception.Message
      try { Write-Log "创建动态省电方案失败：$setupError" } catch { }
      try {
        Restore-PowerSaving -Reason '创建省电方案失败，已回滚'
      }
      catch {
        try { Write-Log "创建失败后的回滚也失败：$($_.Exception.Message)" } catch { }
      }
      throw $setupError
    }

  $recent = New-Object 'System.Collections.Generic.List[double]'
  $lastAdjust = Get-Date
  $lastStatus = [DateTime]::MinValue
  $lastSchemeCheckUtc = [DateTime]::UtcNow
  $lastStateSignature = Get-StateContentSignature -State $state
  $lastStateWriteUtc = [DateTime]::UtcNow
  $lastLoggedQuality = [string]$reading.DataQuality
  $sampleLogFailureLogged = $false
  $memoryWriteFailureLogged = $false
  $lastGpuSignature = Get-GpuStateSignature
  $lastTrayHealthCheckUtc = [DateTime]::MinValue
  $lastTrayRestartUtc = [DateTime]::MinValue
  if ($null -eq $trayLastLaunchUtc) { $trayLastLaunchUtc = [DateTime]::UtcNow }

  try {
    while ($true) {
      if (Test-Path -LiteralPath $StopPath) {
        try {
          Restore-PowerSaving -Reason '收到停止请求'
          try { Write-Log '后台worker已响应停止请求并退出。' } catch { }
        }
        catch {
          try { Write-Log "后台worker响应停止请求时恢复失败：$($_.Exception.Message)" } catch { }
        }
        break
      }

      # 托盘宿主失联看门狗：心跳过期、进程消失或 ready 文件损坏时清理残留并重建。
      $trayCheckNow = [DateTime]::UtcNow
      if (($trayCheckNow - $lastTrayHealthCheckUtc).TotalSeconds -ge $TrayHealthCheckIntervalSeconds) {
        $lastTrayHealthCheckUtc = $trayCheckNow
        try {
          if (-not (Test-TrayHostHealthy -ReadyPath $TrayHostReadyPath -NowUtc $trayCheckNow)) {
            if (($trayCheckNow - $trayLastLaunchUtc).TotalSeconds -ge $TrayLaunchGraceSeconds -and
                ($trayCheckNow - $lastTrayRestartUtc).TotalSeconds -ge $TrayRestartCooldownSeconds) {
              $staleStopped = $false
              try { $staleStopped = Stop-StalePowerSavingTrayHost -ReadyPath $TrayHostReadyPath -ScriptPath $TrayHostScriptPath } catch { }
              if ($staleStopped) {
                Write-Log '检测到托盘宿主失联，已结束残留托盘进程并重新启动托盘。'
              }
              else {
                Write-Log '检测到托盘宿主失联，正在重新启动托盘。'
              }
              Initialize-TrayIcon
              $trayLastLaunchUtc = [DateTime]::UtcNow
              $lastTrayRestartUtc = [DateTime]::UtcNow
            }
          }
        }
        catch {
          try { Write-Log "托盘健康检查或重建失败：$($_.Exception.Message)" } catch { }
        }
      }

      $linkage = Get-CurrentLinkageSettings
      $newLinkageMode = [string]$linkage.Mode
      if ($newLinkageMode -ne $linkageMode) {
        $oldLinkageMode = $linkageMode
        $linkageMode = $newLinkageMode
        $state.LinkageMode = $linkageMode
        $state.AppliedLinkageMode = $linkageMode
        $modeNowUtc = [DateTime]::UtcNow
        if ($linkageMode -eq $script:LinkageModeToolbox) {
          $modeSnapshot = Get-WorkerLinkageSnapshot
          $linkageWaitState = New-LinkageWaitState -Snapshot $modeSnapshot -StartedUtc $modeNowUtc -QuietSeconds $script:LinkageQuietSeconds -MaxWaitSeconds $script:LinkageMaxWaitSeconds
          $linkagePhase = 'WaitingStable'
          $linkageWaitReason = '切换为工具箱联动，等待环境稳定'
          $linkageQuietUntilUtc = $modeNowUtc.AddSeconds([double]$script:LinkageQuietSeconds).ToString('o')
          $linkageActiveSnapshotKey = ''
          $state.LinkageTimeout = $false
          Reset-ControlDisturbance -State $algorithmState -Reason '切换为工具箱联动' -NowUtc $modeNowUtc -WaitSeconds 0
          $recent.Clear()
          $lastAdjust = Get-Date
          $pendingStartupMemory = $null
          $pendingStartupWaitStarted = $false
          Write-Log "运行模式切换：$(Get-LinkageModeLabel -Mode $oldLinkageMode) → 工具箱联动，暂停反馈控制并等待环境稳定。"
        }
        else {
          $linkagePhase = 'Manual'
          $linkageWaitState = $null
          $linkageWaitReason = ''
          $linkageQuietUntilUtc = ''
          $linkageActiveSnapshotKey = ''
          $state.LinkageTimeout = $false
          Reset-ControlDisturbance -State $algorithmState -Reason '切换为纯手动' -NowUtc $modeNowUtc -WaitSeconds $script:ControlStabilizeSeconds
          $recent.Clear()
          $lastAdjust = Get-Date
          Write-Log "运行模式切换：$(Get-LinkageModeLabel -Mode $oldLinkageMode) → 纯手动，恢复原有手动规则并等待 $([int]$script:ControlStabilizeSeconds) 秒稳定。"
        }
      }

      if (Test-Path -LiteralPath $LinkageRearmPath) {
        Remove-Item -LiteralPath $LinkageRearmPath -Force -ErrorAction SilentlyContinue
        if ($linkageMode -eq $script:LinkageModeToolbox) {
          $rearmNowUtc = [DateTime]::UtcNow
          $rearmSnapshot = Get-WorkerLinkageSnapshot
          $linkageWaitState = New-LinkageWaitState -Snapshot $rearmSnapshot -StartedUtc $rearmNowUtc -QuietSeconds $script:LinkageQuietSeconds -MaxWaitSeconds $script:LinkageMaxWaitSeconds
          $linkagePhase = 'WaitingStable'
          $linkageWaitReason = '工具箱重新联动，等待环境稳定'
          $linkageQuietUntilUtc = $rearmNowUtc.AddSeconds([double]$script:LinkageQuietSeconds).ToString('o')
          $linkageActiveSnapshotKey = ''
          $state.LinkageTimeout = $false
          Reset-ControlDisturbance -State $algorithmState -Reason '工具箱重新联动' -NowUtc $rearmNowUtc -WaitSeconds 0
          $recent.Clear()
          $lastAdjust = Get-Date
          $pendingStartupMemory = $null
          $pendingStartupWaitStarted = $false
          Write-Log "收到工具箱重新联动请求，重新进入环境稳定等待（静默 $([int]$script:LinkageQuietSeconds) 秒，最长 $([int]$script:LinkageMaxWaitSeconds) 秒）。"
        }
        else {
          Write-Log '收到重新联动请求，但当前为纯手动模式，已忽略。'
        }
      }

      $control = Read-ControlSettings
      $nowUtc = [DateTime]::UtcNow
      $configUpdate = Update-WorkerConfigReceipt -State $state -Control $control -NowUtc $nowUtc
      $cap = [double]$state.MaximumTargetWatts
      $autoAdjust = [bool]$state.AutoAdjust

      if ($configUpdate.ControlChanged) {
        Reset-ControlDisturbance -State $algorithmState -Reason '配置变化' -NowUtc $nowUtc -WaitSeconds $script:ControlStabilizeSeconds
        $recent.Clear()
        $lastAdjust = Get-Date
        $pendingStartupMemory = $null
        $pendingStartupWaitStarted = $false
        Write-Log "已应用调节窗口设置：软上限$($cap)W，自动调节=$autoAdjust；已清空旧样本并等待 $([int]$script:ControlStabilizeSeconds) 秒稳定。"
        Send-NotificationRequest -Title '功耗设置已更新' -Message "软上限 $($cap.ToString('0.#'))W｜自动调节 $(if ($autoAdjust) { '已开启' } else { '已关闭' })" -Silent -QueueDir $NotificationQueueDir
      }
      elseif ($configUpdate.ReceiptChanged) {
        Write-Log "已确认配置修订号 $([int]$state.AppliedConfigRevision)（控制参数未变化）。"
      }

      if (Test-LinkageWaitingState -Mode $linkageMode -Phase $linkagePhase) {
        $linkageSnapshot = Get-WorkerLinkageSnapshot
        $linkageDecision = Get-LinkageWaitDecision -WaitState $linkageWaitState -Snapshot $linkageSnapshot -NowUtc $nowUtc
        if ([bool]$linkageDecision.Changed) {
          Write-Log "联动等待：检测到电源方案、显卡或显示参数变化，重新计时 $([int]$script:LinkageQuietSeconds) 秒，暂不调整 CPU。"
          Reset-ControlDisturbance -State $algorithmState -Reason '联动等待环境变化' -NowUtc $nowUtc -WaitSeconds 0
          $recent.Clear()
          $lastAdjust = Get-Date
        }
        $linkageQuietUntilUtc = [string]$linkageDecision.QuietUntilUtc
        if ([bool]$linkageDecision.Settled -or [bool]$linkageDecision.TimedOut) {
          $activeForLinkage = Get-ActiveSchemeGuid
          if ($activeForLinkage -ne $state.SaverSchemeGuid) {
            # 等待期间外部工具箱可能切换过电源方案；只在稳定窗口结束后重新应用一次省电方案。
            Set-SaverCpu -SaverGuid $state.SaverSchemeGuid -MaxCpu ([int]$state.CurrentMax)
          }
          $linkagePhase = 'Active'
          $linkageActiveSnapshotKey = [string]$linkageSnapshot.Key
          $linkageWaitReason = ''
          $linkageQuietUntilUtc = ''
          $recent.Clear()
          $lastAdjust = Get-Date
          Reset-ControlDisturbance -State $algorithmState -Reason '联动环境稳定' -NowUtc $nowUtc -WaitSeconds 0
          $lastGpuSignature = [string]$linkageSnapshot.GpuSignature
          $lastSchemeCheckUtc = $nowUtc
          if ([bool]$linkageDecision.TimedOut) {
            $state.LinkageTimeout = $true
            Write-Log "联动等待超时（$([int]$script:LinkageMaxWaitSeconds) 秒）：环境仍在变化，已按当前状态启动反馈控制。"
          }
          else {
            $state.LinkageTimeout = $false
            Write-Log "联动环境已连续 $([int]$script:LinkageQuietSeconds) 秒稳定，进入反馈控制。"
          }
          if (-not $startupNotificationSent) {
            Send-NotificationRequest -Title '动态省电已开启' -Message "工具箱联动环境已稳定；睿频已关闭，当前目标约 $($target.ToString('N1', [System.Globalization.CultureInfo]::InvariantCulture))W，软上限$($cap.ToString('0.#', [System.Globalization.CultureInfo]::InvariantCulture))W。" -QueueDir $NotificationQueueDir
            $startupNotificationSent = $true
          }
        }
      }
      elseif (Test-SchemeCheckDue -NowUtc $nowUtc -LastCheckUtc $lastSchemeCheckUtc -Force:$configUpdate.ControlChanged -IntervalSeconds $SchemeCheckSeconds) {
        $lastSchemeCheckUtc = $nowUtc
        $active = Get-ActiveSchemeGuid
        $schemeAction = Get-LinkageExternalSchemeAction -Mode $linkageMode -ActiveSchemeGuid $active -SaverSchemeGuid $state.SaverSchemeGuid
        if ($schemeAction -eq 'Yield') {
          Write-Log "工具箱联动：检测到活动电源方案已切换为外部方案（$active），主动让出控制并退出，不抢回方案。"
          try {
            Restore-PowerSaving -Reason '工具箱联动让出：外部程序切换电源方案'
            try {
              Send-NotificationRequest -Title '动态省电已让出控制' -Message '检测到外部电源方案切换，已保留外部方案并退出联动；需要时请重新执行 -On。' -QueueDir $NotificationQueueDir
            }
            catch { }
            try { Write-Log '工具箱联动已让出并退出，等待下一次显式 -On。' } catch { }
          }
          catch {
            try { Write-Log "联动让出时清理失败：$($_.Exception.Message)" } catch { }
          }
          break
        }
        if ($schemeAction -eq 'Reapply') {
          # 纯手动模式：若工具箱/Fn+Q切走方案，重新应用省电方案，不修改原恢复方案。
          Set-SaverCpu -SaverGuid $state.SaverSchemeGuid -MaxCpu ([int]$state.CurrentMax)
          Reset-ControlDisturbance -State $algorithmState -Reason '重新应用电源方案' -NowUtc ([DateTime]::UtcNow) -WaitSeconds $script:ControlStabilizeSeconds
          $recent.Clear()
          $lastAdjust = Get-Date
          Write-Log "检测到工具箱或其他程序切换电源方案，已重新应用手动省电方案；已清空旧样本并等待 $([int]$script:ControlStabilizeSeconds) 秒稳定。"
        }
        if ($linkageMode -eq $script:LinkageModeToolbox) {
          $gpuSignature = Get-GpuStateSignature
          if ($null -eq $gpuSignature) { $gpuSignature = '' }
          $displaySignature = Get-LinkageDisplaySignature
          if ($null -eq $displaySignature) { $displaySignature = '' }
          $snapshotCheck = New-LinkageEnvironmentSnapshot -ActiveSchemeGuid $active -GpuSignature $gpuSignature -DisplaySignature $displaySignature
          if ([string]::IsNullOrWhiteSpace($linkageActiveSnapshotKey)) {
            $linkageActiveSnapshotKey = [string]$snapshotCheck.Key
          }
          elseif ([string]$snapshotCheck.Key -ne [string]$linkageActiveSnapshotKey) {
            $linkageActiveSnapshotKey = [string]$snapshotCheck.Key
            $linkageWaitState = New-LinkageWaitState -Snapshot $snapshotCheck -StartedUtc $nowUtc -QuietSeconds $script:LinkageQuietSeconds -MaxWaitSeconds $script:LinkageMaxWaitSeconds
            $linkagePhase = 'WaitingStable'
            $linkageWaitReason = '显卡或显示参数变化，等待稳定'
            $linkageQuietUntilUtc = $nowUtc.AddSeconds([double]$script:LinkageQuietSeconds).ToString('o')
            $state.LinkageTimeout = $false
            Reset-ControlDisturbance -State $algorithmState -Reason '联动环境变化' -NowUtc $nowUtc -WaitSeconds 0
            $recent.Clear()
            $lastAdjust = Get-Date
            $lastGpuSignature = [string]$gpuSignature
            Write-Log "联动模式：检测到显卡或显示参数变化，暂停反馈控制并等待 $([int]$script:LinkageQuietSeconds) 秒稳定（最长 $([int]$script:LinkageMaxWaitSeconds) 秒）。"
          }
        }
        else {
          $gpuSignature = Get-GpuStateSignature
          if (-not [string]::IsNullOrWhiteSpace([string]$gpuSignature)) {
            if ([string]::IsNullOrWhiteSpace([string]$lastGpuSignature)) {
              $lastGpuSignature = [string]$gpuSignature
            }
            elseif ([string]$gpuSignature -ne [string]$lastGpuSignature) {
              $lastGpuSignature = [string]$gpuSignature
              Reset-ControlDisturbance -State $algorithmState -Reason '独显状态变化' -NowUtc ([DateTime]::UtcNow) -WaitSeconds $script:ControlStabilizeSeconds
              $recent.Clear()
              $lastAdjust = Get-Date
              Write-Log "检测到独显状态变化，已清空旧样本并等待 $([int]$script:ControlStabilizeSeconds) 秒稳定。"
            }
          }
        }
      }

      $rawReading = Get-BatteryReading
      $reading = Get-ManagedBatteryReading -SensorState $sensorState -Reading $rawReading -NowUtc ([DateTime]::UtcNow)
      $quality = [string]$reading.DataQuality
      $qualityChanged = ($quality -ne [string]$state.DataQuality)
      $state.DataQuality = $quality
      $state.DataQualityText = [string]$reading.DataQualityText
      $state.DataQualitySuffix = [string]$reading.DataQualitySuffix
      $state.PowerOnlineKnown = [bool]$reading.PowerOnlineKnown
      $state.PowerOnline = if ($reading.PowerOnlineKnown) { [bool]$reading.PowerOnline } else { $null }

      if ($quality -ne $lastLoggedQuality) {
        $oldQualityText = Get-SensorQualityText -Quality $lastLoggedQuality
        if ($quality -eq 'Normal') {
          Write-Log "传感器状态：$oldQualityText → 正常，恢复反馈调节。"
        }
        else {
          Write-Log "传感器状态：$oldQualityText → $($reading.DataQualityText)，保持 CPU 上限 $([int]$state.CurrentMax)%。"
        }
        $lastLoggedQuality = $quality
      }
      if ($qualityChanged -and $quality -ne 'Normal') {
        Reset-ControlAlgorithmEpisodes -State $algorithmState
        $pendingStartupWaitStarted = $false
      }

      if ($quality -eq 'Normal') {
        if ((Test-SensorReadingKnown -Reading $reading -Name 'DischargeWatts') -and
            $null -ne (Get-SensorReadingPropertyValue -Object $reading -Name 'DischargeWatts') -and
            [double](Get-SensorReadingPropertyValue -Object $reading -Name 'DischargeWatts') -gt 0) {
          $recent.Add([double](Get-SensorReadingPropertyValue -Object $reading -Name 'DischargeWatts'))
          if ($recent.Count -gt 6) { $recent.RemoveAt(0) }
        }
        else {
          $recent.Clear()
        }
      }
      elseif ($quality -eq 'Partial' -or $quality -eq 'Unavailable') {
        # 单次异常跳过并保留历史样本；连续2次异常或数据过期时才清空。
        if ([bool](Get-SensorReadingPropertyValue -Object $reading -Name 'ClearRecent')) { $recent.Clear() }
      }
      else {
        # 插电无放电、无电池或过期时清空旧样本，保持当前 CPU 上限，不自动启停。
        $recent.Clear()
      }

      $chargeArg = Get-SensorReadingPropertyValue -Object $reading -Name 'ChargePercent'
      $loadArg = Get-SensorReadingPropertyValue -Object $reading -Name 'CpuLoad'
      $target = [double](Update-ControlTargetState -State $algorithmState -ChargePercent $chargeArg -CpuLoad $loadArg -Cap $cap -AutoAdjust $autoAdjust -DataQuality $quality)

      $now = Get-Date
      if ($null -ne $pendingStartupMemory -and (Test-LinkageFeedbackAllowed -Mode $linkageMode -Phase $linkagePhase)) {
        if ($quality -ne 'Normal') {
          $pendingStartupWaitStarted = $false
        }
        elseif (-not $pendingStartupWaitStarted) {
          Reset-ControlDisturbance -State $algorithmState -Reason '启动稳定上限复用等待' -NowUtc ([DateTime]::UtcNow) -WaitSeconds $script:ControlStabilizeSeconds
          $pendingStartupWaitStarted = $true
          $recent.Clear()
          $lastAdjust = $now
          Write-Log "传感器已恢复正常，等待 $([int]$script:ControlStabilizeSeconds) 秒稳定后判断是否复用最近稳定 CPU 上限。"
        }
        elseif (-not (Test-ControlStabilizing -State $algorithmState -NowUtc ([DateTime]::UtcNow))) {
          $reuseCheck = Test-ControlMemoryReusable -Memory $pendingStartupMemory -Cap $cap -Target $target -AutoAdjust $autoAdjust -NowUtc ([DateTime]::UtcNow)
          if ([bool]$reuseCheck.Reusable) {
            $reuseCpu = [int]$reuseCheck.CpuMax
            $oldReuseCpu = [int]$state.CurrentMax
            if ($reuseCpu -ne $oldReuseCpu) {
              Set-SaverCpuLimit -SaverGuid $state.SaverSchemeGuid -MaxCpu $reuseCpu
              $state.CurrentMax = $reuseCpu
              Write-Log ("启动后复用最近稳定 CPU 上限：{0}%→{1}%。" -f $oldReuseCpu, $reuseCpu)
            }
            else {
              Write-Log "启动后确认复用最近稳定 CPU 上限 $reuseCpu%。"
            }
            $state.StartupCapReused = $true
            $algorithmState.StartupCapReused = $true
            $algorithmState.LastCpuBefore = $reuseCpu
            $algorithmState.LastCpuAfter = $reuseCpu
            $recent.Clear()
          }
          else {
            Write-Log ("启动后未复用稳定 CPU 上限：{0}；保持当前 {1}%。" -f $reuseCheck.Reason, [int]$state.CurrentMax)
          }
          $pendingStartupMemory = $null
          $pendingStartupWaitStarted = $false
          $algorithmState.StabilizeUntilUtc = ''
          $algorithmState.DisturbanceReason = ''
          $lastAdjust = $now
        }
      }

      $adjustDue = ((Test-LinkageFeedbackAllowed -Mode $linkageMode -Phase $linkagePhase) -and $quality -eq 'Normal' -and $recent.Count -ge 6 -and (($now - $lastAdjust).TotalSeconds -ge $AdjustSeconds))
      $statusDue = ((($now - $lastStatus).TotalSeconds -ge $StatusRefreshSeconds))

      if ($configUpdate.ControlChanged -or $qualityChanged) {
        $state.TargetWatts = [double]$target
      }

      if ($adjustDue) {
        $average = ($recent | Measure-Object -Average).Average
        $oldMax = [int]$state.CurrentMax
        $chargeValue = if ($null -ne $chargeArg) { [double]$chargeArg } else { 0.0 }
        $loadValue = $loadArg
        $decision = Get-ControlAdjustmentDecision -State $algorithmState -AverageWatts $average -LoadValue $loadValue -TargetWatts $target -Cap $cap -CurrentMax $oldMax -AutoAdjust $autoAdjust -DataQuality $quality -NowUtc $nowUtc

        if ([int]$decision.NewCpu -ne $oldMax) {
          Set-SaverCpuLimit -SaverGuid $state.SaverSchemeGuid -MaxCpu ([int]$decision.NewCpu)
          $state.CurrentMax = [int]$decision.NewCpu
          Write-Log ("电量{0}%，负载{1}%，平均放电{2:N1}W，目标{3:N1}W，CPU上限{4}%→{5}%（{6}）。" -f $chargeValue, $loadValue, $average, $target, $oldMax, [int]$decision.NewCpu, $decision.Action)
        }
        elseif ([bool]$decision.NotifyBasePower) {
          Write-Log ("CPU已到下限，连续{0}个周期平均放电仍约{1:N1}W，超过软上限{2}W。已标记基础功耗超限，保持安全下限，未自动关闭程序或调整亮度。" -f [int]$decision.FloorOverStreak, $average, $cap)
          Send-NotificationRequest -Title ("基础功耗已超过{0}W软上限" -f $cap.ToString('0.#')) -Message ("CPU已处于{0}%安全下限，30秒平均放电仍约{1:N1}W。请降低屏幕亮度、关闭独显或减少外设和后台负载；程序会保持安全下限。" -f [int]$MinimumMaxCpu, $average) -QueueDir $NotificationQueueDir
        }
        if ([bool]$decision.BasePowerCleared) {
          Write-Log '基础功耗超限标记已解除。'
        }
        if ([bool]$decision.NewlyStable) {
          try {
            Write-ControlAlgorithmMemory -Path $ControlMemoryPath -CpuMax ([int]$state.CurrentMax) -Cap $cap -Target $target -NowUtc ([DateTime]::UtcNow)
            $controlMemory = [pscustomobject]@{
              Version = 1
              LastStableCpuMax = [int]$state.CurrentMax
              StableAtUtc = [DateTime]::UtcNow.ToString('o')
              CapWatts = [double]$cap
              TargetWatts = [double]$target
            }
            $memoryWriteFailureLogged = $false
          }
          catch {
            if (-not $memoryWriteFailureLogged) {
              try { Write-Log "写入控制算法记忆失败：$($_.Exception.Message)" } catch { }
              $memoryWriteFailureLogged = $true
            }
          }
        }

        $state.TargetWatts = [double]$target
        $lastAdjust = $now
      }

      $state.ChargeBand = [string]$algorithmState.ChargeBand
      $state.LoadBand = [string]$algorithmState.LoadBand
      $state.RecoveryStreak = [int]$algorithmState.RecoveryStreak
      $state.StableStreak = [int]$algorithmState.StableStreak
      $state.FloorOverStreak = [int]$algorithmState.FloorOverStreak
      $state.BasePowerExceedsLimit = [bool]$algorithmState.BasePowerExceedsLimit
      $state.BasePowerExceededAtUtc = [string]$algorithmState.BasePowerExceededAtUtc
      $state.BasePowerAverageWatts = $algorithmState.BasePowerAverageWatts
      $state.StabilizeUntilUtc = [string]$algorithmState.StabilizeUntilUtc
      $state.DisturbanceReason = [string]$algorithmState.DisturbanceReason
      $state.StartupCapReused = [bool]$algorithmState.StartupCapReused
      $state.LastAlgorithmAction = [string]$algorithmState.LastAction
      $state.LinkageMode = $linkageMode
      $state.AppliedLinkageMode = $linkageMode
      $state.LinkagePhase = $linkagePhase
      $state.LinkageQuietUntilUtc = $linkageQuietUntilUtc
      $state.LinkageWaitReason = $linkageWaitReason

      if ($statusDue) {
        $statusAverage = 0.0
        $statusSamples = $recent.Count
        if ($statusSamples -gt 0) { $statusAverage = ($recent | Measure-Object -Average).Average }
        Write-RunningStatus -Reading $reading -AverageWatts $statusAverage -TargetWatts ([double]$target) -Cap $cap -AutoAdjust $autoAdjust -CurrentMax ([int]$state.CurrentMax) -RecentSamples $statusSamples -BasePowerExceedsLimit ([bool]$state.BasePowerExceedsLimit) -LinkageMode $linkageMode -LinkagePhase $linkagePhase -LinkageWaitReason $linkageWaitReason | Out-Null
        $lastStatus = $now
      }

      $csvAverage = $null
      if ($recent.Count -gt 0) { $csvAverage = ($recent | Measure-Object -Average).Average }
      $csvWritten = Write-SensorSampleCsv -LogDir $LogDir -Reading $reading -AverageWatts $csvAverage -RecentSamples $recent.Count -TargetWatts ([double]$target) -CapWatts $cap -CurrentMax ([int]$state.CurrentMax)
      if (-not $csvWritten) {
        if (-not $sampleLogFailureLogged) {
          try { Write-Log '采样记录 CSV 写入失败，将自动重试；不影响省电控制。' } catch { }
          $sampleLogFailureLogged = $true
        }
      }
      elseif ($sampleLogFailureLogged) {
        try { Write-Log '采样记录 CSV 已恢复写入。' } catch { }
        $sampleLogFailureLogged = $false
      }

      $persist = Save-WorkerStateWhenNeeded -State $state -LastSignature $lastStateSignature -LastWriteUtc $lastStateWriteUtc -NowUtc ([DateTime]::UtcNow) -HeartbeatIntervalSeconds $HeartbeatWriteSeconds
      $lastStateSignature = $persist.Signature
      $lastStateWriteUtc = $persist.LastWriteUtc

      Wait-WorkerInterval -Seconds $SampleSeconds
    }
  }
  catch {
    $workerError = $_.Exception.Message
    try { Write-Log "后台worker发生错误：$workerError" } catch { }
    try {
      Restore-PowerSaving -Reason '后台worker异常，已恢复原方案'
    }
    catch {
      try { Write-Log "后台worker异常后的恢复失败：$($_.Exception.Message)" } catch { }
    }
  }
  finally {
    if ($null -ne $script:TrayIcon) {
      $script:TrayIcon.Visible = $false
      $script:TrayIcon.Dispose()
      $script:TrayIcon = $null
    }
    Remove-Item -LiteralPath $StopPath -Force -ErrorAction SilentlyContinue
  }
  }
  finally {
    Exit-NamedMutex $workerLock
  }
}

if ($On -and $Off) { throw '-On 和 -Off 不能同时使用。' }
if ($On) {
  Enable-PowerSaving
}
elseif ($Off) {
  Disable-PowerSaving
}
elseif ($Worker) {
  Start-Worker
}
else {
  Write-Output '纯手动模式：执行 -On 开启，执行 -Off 关闭；不会根据拔插电自动启停。'
  Write-Output '点击通知中的“调整功耗”可设置软上限和自动调节；日志位于用户数据目录 %LocalAppData%\PowerSavingPlan\logs。'
}
