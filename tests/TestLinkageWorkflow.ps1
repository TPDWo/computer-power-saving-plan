# 测试联动工作流.ps1
# 在临时项目副本中用桩传感器、桩电源方案和缩短后的静默窗口驱动真实 Start-Worker 主循环，
# 验证：等待稳定阶段不调 CPU、重新联动请求会重置静默计时、稳定后只应用一次并延迟启动通知、
# 运行中外部切走方案时主动让出并退出。
# 不触碰正式目录、正式配置、真实电源方案和 LLT 配置。

$ErrorActionPreference = 'Stop'
$projectDir = Split-Path -Parent $PSScriptRoot
$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ('BatterySaverLinkageFlowTest_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
Get-ChildItem -LiteralPath $projectDir -Filter '*.ps1' -File | ForEach-Object {
  Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $tempDir $_.Name) -Force
}

$script:testFailures = New-Object 'System.Collections.Generic.List[string]'
function Assert-True {
  param([bool]$Condition, [string]$Message)
  if (-not $Condition) {
    $script:testFailures.Add($Message)
    Write-Output ('失败：' + $Message)
  }
  else {
    Write-Output ('通过：' + $Message)
  }
}

try {
  $env:POWER_SAVING_PLAN_DATA_ROOT = $tempDir
  $null = . (Join-Path $tempDir 'PowerSavingWorker.ps1')
  $null = Save-PowerSettingsFile -Path $SettingsPath -MaximumTargetWatts 18 -AutoAdjust $true -IsCustom $false
  $null = Save-LinkageSettingsFile -Path $LinkageSettingsPath -Mode 'Toolbox'

  # 缩短静默窗口并让方案检查每轮执行，避免测试等待 30 秒。
  $script:LinkageQuietSeconds = 0.9
  $script:LinkageMaxWaitSeconds = 4.0
  $SchemeCheckSeconds = 0

  $script:originalGuid = '11111111-1111-1111-1111-111111111111'
  $script:saverGuid = '33333333-3333-3333-3333-333333333333'
  $script:thirdGuid = '44444444-4444-4444-4444-444444444444'
  $script:mockActive = '55555555-5555-5555-5555-555555555555'
  $script:mockExternalWaitScheme = $script:mockActive
  $script:mockSchemes = @{
    $script:originalGuid = '原方案'
    $script:saverGuid = $PlanName
    $script:thirdGuid = '工具箱方案'
    $script:mockExternalWaitScheme = '等待期间方案'
  }
  $script:applyCpuCalls = 0
  $script:limitCalls = 0
  $script:events = New-Object 'System.Collections.Generic.List[string]'
  $script:phaseLog = New-Object 'System.Collections.Generic.List[string]'
  $script:lastPhase = ''
  $script:rearmWritten = $false
  $script:rearmWrittenAt = $null
  $script:settledAt = $null
  $script:yieldTriggered = $false
  $script:startedAt = Get-Date
  $script:observedWaitingFields = $null
  $script:runMode = 'Toolbox'
  $script:manualStopWritten = $false
  $script:trayHealthy = $true
  $script:trayInitCalls = 0
  $script:trayUnhealthyInjected = $false

  function Test-IsAdministrator { return $true }
  function Enter-NamedMutex { param([string]$Name, [int]$TimeoutSeconds) return [pscustomobject]@{ Abandoned = $false; Name = $Name } }
  function Exit-NamedMutex { param($Handle) }
  function Initialize-TrayIcon { $script:trayInitCalls++ }
  function Test-TrayHostHealthy { param([string]$ReadyPath, [double]$HeartbeatTimeoutSeconds = 15, [datetime]$NowUtc = [DateTime]::UtcNow) return $script:trayHealthy }
  function Stop-StalePowerSavingTrayHost { param([string]$ReadyPath, [string]$ScriptPath, [double]$MinimumAgeSeconds = 2.0) return $false }
  function Clear-SystemToastNotification { param([string]$LogPath = '') return $true }
  function Clear-NotificationQueue { param([string]$QueueDir) }
  function Send-NotificationRequest {
    param([string]$Title, [string]$Message, [string]$QueueDir, [switch]$Silent, [int]$DurationSeconds = 0)
    $script:events.Add('notify:' + $Title)
  }
  function Get-ActiveSchemeGuid { return [string]$script:mockActive }
  function Test-SchemeExists {
    param([string]$Guid)
    if ([string]::IsNullOrWhiteSpace($Guid)) { return $false }
    return $script:mockSchemes.ContainsKey(([string]$Guid).ToLowerInvariant())
  }
  function Remove-PowerScheme {
    param([string]$Guid)
    $normalized = ([string]$Guid).ToLowerInvariant()
    if ($script:mockActive -eq $normalized) { throw '模拟删除失败：不能删除活动方案' }
    if ($script:mockSchemes.ContainsKey($normalized)) { $script:mockSchemes.Remove($normalized) }
  }
  function Get-SchemeGuidsByName {
    param([string]$Name)
    $result = @()
    foreach ($key in @($script:mockSchemes.Keys)) { if ($script:mockSchemes[$key] -eq $Name) { $result += $key } }
    return $result
  }
  function Restore-ActiveSchemeAfterSaver {
    param([string]$OriginalGuid, [string]$AvoidGuid)
    $script:mockActive = $OriginalGuid
    return 'Original'
  }
  function New-PowerSavingSetup {
    param([string]$WorkerInstanceId, [int]$InitialCpuMax = 60)
    $tx = New-PowerTransaction -OriginalGuid $script:originalGuid -SaverGuid $script:saverGuid -WorkerInstanceId $WorkerInstanceId -Stage 'Created'
    return [pscustomobject]@{
      OriginalSchemeGuid = $script:originalGuid
      SaverSchemeGuid = $script:saverGuid
      Transaction = $tx
    }
  }
  function Set-SaverCpu {
    param([string]$SaverGuid, [int]$MaxCpu)
    $script:applyCpuCalls++
    $script:settledAt = Get-Date
    $script:events.Add('apply-cpu')
    $script:mockActive = $script:saverGuid
  }
  function Set-SaverCpuLimit {
    param([string]$SaverGuid, [int]$MaxCpu)
    $script:limitCalls++
  }
  function Get-GpuStateSignature { return 'gpu-A' }
  function Get-LinkageDisplaySignature { return 'display-A' }
  function Get-BatteryReading { return $script:fakeReading }
  function Get-ManagedBatteryReading {
    param([object]$SensorState, [object]$Reading, [DateTime]$NowUtc)
    return $script:fakeReading
  }
  function Write-SensorSampleCsv {
    param([string]$LogDir, [object]$Reading, [object]$AverageWatts, [int]$RecentSamples, [double]$TargetWatts, [double]$CapWatts, [int]$CurrentMax)
    return $true
  }
  function Wait-WorkerInterval {
    param([double]$Seconds)
    Start-Sleep -Milliseconds 120
    if (Test-Path -LiteralPath $StatePath) {
      try {
        $stateNow = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $phase = [string]$stateNow.LinkagePhase
        if ($phase -ne $script:lastPhase) {
          $script:lastPhase = $phase
          $script:phaseLog.Add($phase)
        }
        if ($script:runMode -eq 'Toolbox' -and $phase -eq 'WaitingStable' -and $null -eq $script:observedWaitingFields) {
          $script:observedWaitingFields = [pscustomobject]@{
            LinkageMode = [string]$stateNow.LinkageMode
            LinkagePhase = [string]$stateNow.LinkagePhase
            LinkageWaitReason = [string]$stateNow.LinkageWaitReason
            LinkageQuietUntilUtc = [string]$stateNow.LinkageQuietUntilUtc
          }
        }
        if ($script:runMode -eq 'Toolbox' -and $phase -eq 'Active' -and -not $script:yieldTriggered) {
          $script:yieldTriggered = $true
          $script:mockActive = $script:thirdGuid
          $script:events.Add('external-switch')
        }
      }
      catch { }
    }
    if ($script:runMode -eq 'Watchdog') {
      if ($script:applyCpuCalls -ge 1 -and -not $script:trayUnhealthyInjected) {
        $script:trayHealthy = $false
        $script:trayUnhealthyInjected = $true
      }
      if ($script:trayInitCalls -ge 2 -and -not $script:manualStopWritten) {
        Write-AtomicTextFile -Path $StopPath -Content 'stop'
        $script:manualStopWritten = $true
        $script:events.Add('stop-written')
      }
      return
    }
    if ($script:runMode -eq 'Manual') {
      if (-not $script:manualStopWritten -and $script:applyCpuCalls -ge 1) {
        Write-AtomicTextFile -Path $StopPath -Content 'stop'
        $script:manualStopWritten = $true
        $script:events.Add('stop-written')
      }
      return
    }
    $elapsed = ((Get-Date) - $script:startedAt).TotalSeconds
    if (-not $script:rearmWritten -and $elapsed -ge 0.30) {
      Write-AtomicTextFile -Path $LinkageRearmPath -Content 'rearm-from-test'
      $script:rearmWritten = $true
      $script:rearmWrittenAt = Get-Date
      $script:events.Add('rearm-written')
    }
  }

  $script:fakeReading = [pscustomobject]@{
    DataQuality = 'Normal'
    DataQualityText = '正常'
    DataQualitySuffix = ''
    DischargeWatts = 12.0; DischargeKnown = $true
    RemainingWh = 40.0; RemainingKnown = $true
    ChargePercent = 65.0; ChargeKnown = $true
    CpuLoad = 20.0; CpuLoadKnown = $true
    PowerOnline = $false; PowerOnlineKnown = $true
    MissingFields = @()
    ClearRecent = $false
  }

  $null = Start-Worker

  Assert-True (-not (Test-Path -LiteralPath $StatePath)) '联动让出退出后运行状态已清理'
  Assert-True (-not (Test-Path -LiteralPath $TransactionPath)) '联动让出退出后事务文件已清理'
  Assert-True (-not (Test-Path -LiteralPath $LinkageRearmPath)) '联动让出退出后重新联动请求文件已清理'
  Assert-True (-not $script:mockSchemes.ContainsKey($script:saverGuid)) '联动让出后专用动态省电方案已删除'
  Assert-True ($script:mockActive -eq $script:thirdGuid) '联动让出后保留外部工具方案'
  Assert-True ($script:applyCpuCalls -eq 1) ("等待稳定期间不反复应用 CPU 方案，只在稳定后应用一次（实际 $($script:applyCpuCalls) 次）")
  Assert-True ($script:limitCalls -eq 0) ("等待稳定阶段不调整 CPU 上限（实际 $($script:limitCalls) 次）")
  Assert-True ($script:rearmWritten -and $null -ne $script:rearmWrittenAt -and $null -ne $script:settledAt) '测试确实写入重新联动请求并触发稳定应用'
  if ($script:rearmWritten -and $null -ne $script:settledAt) {
    $afterRearmSeconds = ($script:settledAt - $script:rearmWrittenAt).TotalSeconds
    Assert-True ($afterRearmSeconds -ge 0.75) ("重新联动请求重置静默计时（请求后 $([math]::Round($afterRearmSeconds,2)) 秒才稳定）")
  }
  Assert-True ($null -ne $script:observedWaitingFields -and $script:observedWaitingFields.LinkageMode -eq 'Toolbox' -and $script:observedWaitingFields.LinkagePhase -eq 'WaitingStable' -and -not [string]::IsNullOrWhiteSpace($script:observedWaitingFields.LinkageQuietUntilUtc)) '等待阶段状态文件可观测 LinkageMode/LinkagePhase/LinkageQuietUntilUtc'
  Assert-True (($script:phaseLog -join ',') -match 'WaitingStable' -and ($script:phaseLog -join ',') -match 'Active') '主循环经历等待稳定到反馈控制的活动阶段'
  $applyIndex = $script:events.IndexOf('apply-cpu')
  $startupNotifyIndex = -1
  $yieldNotifyIndex = -1
  for ($i = 0; $i -lt $script:events.Count; $i++) {
    if ($script:events[$i] -eq 'notify:动态省电已开启') { $startupNotifyIndex = $i }
    if ($script:events[$i] -eq 'notify:动态省电已让出控制') { $yieldNotifyIndex = $i }
  }
  Assert-True ($applyIndex -ge 0 -and $startupNotifyIndex -gt $applyIndex) '联动启动通知延迟到稳定并应用省电方案之后发送'
  Assert-True ($yieldNotifyIndex -gt $startupNotifyIndex) '联动让出后发送一次让出通知'
  Assert-True ($script:events.IndexOf('rearm-written') -lt $applyIndex) '重新联动请求发生在等待稳定阶段'

  # 场景2：纯手动模式仍按旧行为重新应用省电方案，不退让、不进入等待。
  $script:runMode = 'Manual'
  $script:manualStopWritten = $false
  $script:applyCpuCalls = 0
  $script:limitCalls = 0
  $script:events.Clear()
  $script:phaseLog.Clear()
  $script:lastPhase = ''
  $script:mockSchemes[$script:saverGuid] = $PlanName
  $script:mockActive = $script:mockExternalWaitScheme
  $null = Save-LinkageSettingsFile -Path $LinkageSettingsPath -Mode 'Manual'
  $null = Start-Worker
  Assert-True ($script:applyCpuCalls -eq 1) ("纯手动模式外部切走方案时仍重新应用一次省电方案（实际 $($script:applyCpuCalls) 次）")
  Assert-True (-not $script:events.Contains('notify:动态省电已让出控制')) '纯手动模式不会让出控制'
  Assert-True ($script:events.Contains('notify:动态省电已开启')) '纯手动模式启动时立即发送开启通知'
  Assert-True ($script:phaseLog -contains 'Manual') '纯手动模式状态保持 Manual 阶段'
  Assert-True ($script:mockActive -eq $script:originalGuid) '纯手动模式停止后恢复原电源方案'
  Assert-True (-not (Test-Path -LiteralPath $StatePath) -and -not (Test-Path -LiteralPath $TransactionPath)) '纯手动模式停止后清理状态与事务'

  # 场景3：托盘宿主失联超过启动宽限后，worker 看门狗应清理重建并记录日志。
  $script:runMode = 'Watchdog'
  $script:manualStopWritten = $false
  $script:applyCpuCalls = 0
  $script:limitCalls = 0
  $script:events.Clear()
  $script:phaseLog.Clear()
  $script:lastPhase = ''
  $script:trayHealthy = $true
  $script:trayInitCalls = 0
  $script:trayUnhealthyInjected = $false
  $script:mockSchemes[$script:saverGuid] = $PlanName
  $script:mockActive = $script:mockExternalWaitScheme
  $null = Save-LinkageSettingsFile -Path $LinkageSettingsPath -Mode 'Manual'
  $logBefore = ''
  if (Test-Path -LiteralPath $LogPath) { $logBefore = [System.IO.File]::ReadAllText($LogPath, [System.Text.Encoding]::UTF8) }
  $null = Start-Worker
  $logAfter = ''
  if (Test-Path -LiteralPath $LogPath) { $logAfter = [System.IO.File]::ReadAllText($LogPath, [System.Text.Encoding]::UTF8) }
  $logDelta = if ($logAfter.Length -ge $logBefore.Length) { $logAfter.Substring($logBefore.Length) } else { $logAfter }
  Assert-True ($script:trayInitCalls -ge 2) ("托盘失联后 worker 应重新初始化托盘（实际 $($script:trayInitCalls) 次）")
  Assert-True ($logDelta.Contains('检测到托盘宿主失联，正在重新启动托盘。')) '托盘失联重建应写入日志'
  Assert-True (-not (Test-Path -LiteralPath $StatePath) -and -not (Test-Path -LiteralPath $TransactionPath)) '看门狗场景停止后清理状态与事务'

  Write-Output ('完成，共 ' + $script:testFailures.Count + ' 项失败。')
}
finally {
  Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:testFailures.Count -gt 0) {
  [Environment]::Exit(1)
}