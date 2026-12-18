# 测试LinkageMode.ps1
# 覆盖联动设置读写与回退、环境快照与静默状态机、外部切走方案的动作区分、
# 重复 -On 写重新联动请求、联动让出时保留外部方案并清理专用方案与请求文件。
# 使用临时目录与桩函数，不触碰正式配置、正式状态、真实电源方案和 LLT 配置。

$ErrorActionPreference = 'Stop'
$projectDir = Split-Path -Parent $PSScriptRoot
$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ('BatterySaverLinkageTest_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
$env:POWER_SAVING_PLAN_DATA_ROOT = $tempDir
$null = . (Join-Path $projectDir 'PowerSavingWorker.ps1')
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

function Assert-Equal {
  param([object]$Actual, [object]$Expected, [string]$Message)
  if ([string]$Actual -ne [string]$Expected) {
    $script:testFailures.Add(("{0} 实际=[{1}] 期望=[{2}]" -f $Message, $Actual, $Expected))
    Write-Output ('失败：' + $Message + ' 实际=' + [string]$Actual + ' 期望=' + [string]$Expected)
  }
  else {
    Write-Output ('通过：' + $Message)
  }
}

$LogDir = Join-Path $tempDir 'logs'
$LogPath = Join-Path $LogDir 'power-saving.log'
$OldLogPath = Join-Path $LogDir 'power-saving.old.log'
$StatusPath = Join-Path $LogDir 'current-status.txt'
$StatePath = Join-Path $tempDir 'state.json'
$TransactionPath = Join-Path $tempDir 'power-plan-transaction.json'
$StopPath = Join-Path $tempDir 'stop-power-saving.request'
$LinkageRearmPath = Join-Path $tempDir 'linkage-rearm.request'
$LinkageSettingsPath = Join-Path $tempDir 'linkage-settings.json'
$SettingsPath = Join-Path $tempDir 'settings.json'

$script:originalGuid = '11111111-1111-1111-1111-111111111111'
$script:balancedGuid = '22222222-2222-2222-2222-222222222222'
$script:saverGuid = '33333333-3333-3333-3333-333333333333'
$script:thirdGuid = '44444444-4444-4444-4444-444444444444'
$script:mockSchemes = @{}
$script:mockActive = ''
$script:mockSchemes = @{
  $script:originalGuid = '原方案'
  $script:balancedGuid = '平衡'
  $script:saverGuid = $PlanName
  $script:thirdGuid = '工具箱方案'
}
$script:mockActive = $script:thirdGuid

function Get-ActiveSchemeGuid { return [string]$script:mockActive }
function Test-SchemeExists {
  param([string]$Guid)
  if ([string]::IsNullOrWhiteSpace($Guid)) { return $false }
  return $script:mockSchemes.ContainsKey(([string]$Guid).ToLowerInvariant())
}
function Set-ActiveScheme {
  param([string]$Guid)
  $normalized = ([string]$Guid).ToLowerInvariant()
  if (-not $script:mockSchemes.ContainsKey($normalized)) { throw "模拟切换失败：方案不存在 $normalized" }
  $script:mockActive = $normalized
}
function Set-BalancedScheme { $script:mockActive = $script:balancedGuid }
function Remove-PowerScheme {
  param([string]$Guid)
  $normalized = ([string]$Guid).ToLowerInvariant()
  if ($script:mockActive -eq $normalized) { throw "模拟删除失败：不能删除活动方案 $normalized" }
  if ($script:mockSchemes.ContainsKey($normalized)) { $script:mockSchemes.Remove($normalized) }
}
function Get-SchemeGuidsByName {
  param([string]$Name)
  $result = @()
  foreach ($key in @($script:mockSchemes.Keys)) {
    if ($script:mockSchemes[$key] -eq $Name) { $result += $key }
  }
  return $result
}
function Restore-ActiveSchemeAfterSaver {
  param([string]$OriginalGuid, [string]$AvoidGuid)
  if ($script:mockSchemes.ContainsKey($script:originalGuid)) { $script:mockActive = $script:originalGuid; return 'Original' }
  if ($script:mockSchemes.ContainsKey($script:balancedGuid)) { $script:mockActive = $script:balancedGuid; return 'Balanced' }
  throw '没有可恢复的电源方案'
}

try {
  Initialize-Files | Out-Null

  # 1. 联动设置读写、默认值、损坏与非法值回退
  $missing = Read-LinkageSettingsFile -Path (Join-Path $tempDir '不存在.json')
  Assert-True ($missing.Success -and $missing.IsDefault -and -not $missing.FileExists -and $missing.Mode -eq 'Manual') '联动设置缺失时默认为纯手动'
  Assert-Equal (ConvertTo-LinkageMode -Mode ' Toolbox ') 'Toolbox' '模式解析忽略首尾空格与大小写'
  Assert-True ($null -eq (ConvertTo-LinkageMode -Mode 'Auto')) '非法模式解析返回空值'
  Assert-Equal (Get-LinkageModeLabel -Mode 'Toolbox') '工具箱联动' '工具箱联动标签正确'
  Assert-Equal (Get-LinkageModeLabel -Mode 'Manual') '纯手动' '纯手动标签正确'

  $saved = Save-LinkageSettingsFile -Path $LinkageSettingsPath -Mode 'Toolbox'
  Assert-Equal $saved.SchemaVersion 1 '联动设置架构版本为1'
  Assert-Equal $saved.Mode 'Toolbox' '联动设置保存模式正确'
  $readBack = Read-LinkageSettingsFile -Path $LinkageSettingsPath
  Assert-True ($readBack.Success -and $readBack.Mode -eq 'Toolbox' -and $readBack.SchemaVersion -eq 1 -and -not $readBack.IsDefault) '联动设置原子保存后可正确读取'

  $settingsPathBackup = $SettingsPath
  [System.IO.File]::WriteAllText($SettingsPath, '{"SchemaVersion":2,"Revision":7,"MaximumTargetWatts":18,"AutoAdjust":true,"IsCustom":false}', (New-Object System.Text.UTF8Encoding($false)))
  $powerHashBefore = (Get-FileHash -LiteralPath $SettingsPath -Algorithm SHA256).Hash
  $null = Save-LinkageSettingsFile -Path $LinkageSettingsPath -Mode 'Manual'
  $powerHashAfter = (Get-FileHash -LiteralPath $SettingsPath -Algorithm SHA256).Hash
  Assert-Equal $powerHashAfter $powerHashBefore '保存联动模式不改写功耗设置文件'
  Assert-Equal $SettingsPath $settingsPathBackup '测试功耗设置路径保持临时路径'

  [System.IO.File]::WriteAllText($LinkageSettingsPath, '{not-json', (New-Object System.Text.UTF8Encoding($false)))
  $broken = Read-LinkageSettingsFile -Path $LinkageSettingsPath
  Assert-True (-not $broken.Success -and $broken.Mode -eq 'Manual' -and -not [string]::IsNullOrWhiteSpace($broken.ErrorMessage)) '损坏的联动设置回退纯手动并返回原因'
  $fallback = Get-CurrentLinkageSettings
  Assert-True ($fallback.Mode -eq 'Manual' -and -not $fallback.ReadSucceeded) '当前联动设置读取损坏文件时回退纯手动'
  Assert-True ((Get-Content -LiteralPath $LogPath -Raw -Encoding UTF8) -match '联动设置读取失败') '联动设置损坏时记录日志'

  [System.IO.File]::WriteAllText($LinkageSettingsPath, '{"SchemaVersion":1,"Mode":"Auto"}', (New-Object System.Text.UTF8Encoding($false)))
  $invalidMode = Read-LinkageSettingsFile -Path $LinkageSettingsPath
  Assert-True (-not $invalidMode.Success -and $invalidMode.Mode -eq 'Manual' -and $invalidMode.ErrorMessage -match '无效') '非法模式值回退纯手动'
  [System.IO.File]::WriteAllText($LinkageSettingsPath, '{"SchemaVersion":2,"Mode":"Toolbox"}', (New-Object System.Text.UTF8Encoding($false)))
  $futureSchema = Read-LinkageSettingsFile -Path $LinkageSettingsPath
  Assert-True (-not $futureSchema.Success -and $futureSchema.Mode -eq 'Manual') '过新架构版本回退纯手动'

  $null = Save-LinkageSettingsFile -Path $LinkageSettingsPath -Mode 'Toolbox'
  $validCurrent = Get-CurrentLinkageSettings
  Assert-True ($validCurrent.Mode -eq 'Toolbox' -and $validCurrent.ReadSucceeded) '当前联动设置可读取有效工具箱联动模式'

  # 2. 模式动作区分与静默允许判断
  Assert-Equal (Get-LinkageExternalSchemeAction -Mode 'Manual' -ActiveSchemeGuid $script:thirdGuid -SaverSchemeGuid $script:saverGuid) 'Reapply' '纯手动模式外部切走方案仍重新应用'
  Assert-Equal (Get-LinkageExternalSchemeAction -Mode 'Toolbox' -ActiveSchemeGuid $script:thirdGuid -SaverSchemeGuid $script:saverGuid) 'Yield' '工具箱联动模式外部切走方案时让出'
  Assert-Equal (Get-LinkageExternalSchemeAction -Mode 'Toolbox' -ActiveSchemeGuid $script:saverGuid.ToUpperInvariant() -SaverSchemeGuid $script:saverGuid) 'None' '活动方案仍是省电方案时不切换'
  Assert-True (-not (Test-LinkageFeedbackAllowed -Mode 'Toolbox' -Phase 'WaitingStable')) '工具箱联动等待稳定阶段禁止反馈调节'
  Assert-True (Test-LinkageFeedbackAllowed -Mode 'Toolbox' -Phase 'Active') '工具箱联动反馈控制阶段允许调节'
  Assert-True (Test-LinkageFeedbackAllowed -Mode 'Manual' -Phase 'Manual') '纯手动模式允许反馈调节'
  Assert-True (Test-LinkageWaitingState -Mode 'Toolbox' -Phase 'WaitingStable') '等待稳定状态识别正确'
  Assert-True (-not (Test-LinkageWaitingState -Mode 'Manual' -Phase 'WaitingStable')) '纯手动模式不进入联动等待状态'

  # 3. 环境快照与静默状态机（连续15秒稳定；变化重置；最长60秒超时）
  $baseUtc = [DateTime]::UtcNow
  $snapA = New-LinkageEnvironmentSnapshot -ActiveSchemeGuid $script:saverGuid -GpuSignature 'gpu-A' -DisplaySignature 'display-A'
  $snapB = New-LinkageEnvironmentSnapshot -ActiveSchemeGuid $script:saverGuid -GpuSignature 'gpu-B' -DisplaySignature 'display-A'
  $snapC = New-LinkageEnvironmentSnapshot -ActiveSchemeGuid $script:thirdGuid -GpuSignature 'gpu-B' -DisplaySignature 'display-A'
  $snapD = New-LinkageEnvironmentSnapshot -ActiveSchemeGuid $script:thirdGuid -GpuSignature 'gpu-B' -DisplaySignature 'display-B'
  Assert-True ($snapA.Key -ne $snapB.Key -and $snapB.Key -ne $snapC.Key -and $snapC.Key -ne $snapD.Key) '显卡、电源方案或显示参数任一变化都会改变快照签名'

  $wait = New-LinkageWaitState -Snapshot $snapA -StartedUtc $baseUtc -QuietSeconds 15 -MaxWaitSeconds 60
  $d14 = Get-LinkageWaitDecision -WaitState $wait -Snapshot $snapA -NowUtc $baseUtc.AddSeconds(14)
  Assert-True (-not $d14.Settled -and -not $d14.TimedOut) '连续稳定14秒尚未结束等待'
  $d15 = Get-LinkageWaitDecision -WaitState $wait -Snapshot $snapA -NowUtc $baseUtc.AddSeconds(15)
  Assert-True ($d15.Settled -and -not $d15.TimedOut) '连续稳定15秒后结束等待'

  $waitReset = New-LinkageWaitState -Snapshot $snapA -StartedUtc $baseUtc -QuietSeconds 15 -MaxWaitSeconds 60
  $r10 = Get-LinkageWaitDecision -WaitState $waitReset -Snapshot $snapB -NowUtc $baseUtc.AddSeconds(10)
  Assert-True ($r10.Changed -and -not $r10.Settled -and [math]::Abs($r10.QuietElapsedSeconds) -lt 0.001) '环境变化重置静默计时'
  $r24 = Get-LinkageWaitDecision -WaitState $waitReset -Snapshot $snapB -NowUtc $baseUtc.AddSeconds(24)
  Assert-True (-not $r24.Settled) '重置后稳定14秒仍不结束'
  $r25 = Get-LinkageWaitDecision -WaitState $waitReset -Snapshot $snapB -NowUtc $baseUtc.AddSeconds(25)
  Assert-True ($r25.Settled) '重置后连续稳定15秒结束等待'

  $waitTimeout = New-LinkageWaitState -Snapshot $snapA -StartedUtc $baseUtc -QuietSeconds 15 -MaxWaitSeconds 60
  $timeoutDecision = $null
  for ($second = 0; $second -le 60; $second += 5) {
    $snapAt = New-LinkageEnvironmentSnapshot -ActiveSchemeGuid $script:saverGuid -GpuSignature ('gpu-' + $second) -DisplaySignature 'display-A'
    $timeoutDecision = Get-LinkageWaitDecision -WaitState $waitTimeout -Snapshot $snapAt -NowUtc $baseUtc.AddSeconds($second)
    if ($second -lt 60) {
      Assert-True (-not $timeoutDecision.Settled -and -not $timeoutDecision.TimedOut) "持续变化第 $second 秒未提前结束等待"
    }
  }
  Assert-True ($timeoutDecision.TimedOut -and -not $timeoutDecision.Settled) '持续变化达到60秒时按超时处理'

  $displaySignature = Get-LinkageDisplaySignature
  Assert-True ($displaySignature -is [string]) '显示参数签名函数返回字符串而不抛出异常'

  # 4. 运行文案与当前状态文件可观测字段
  $toolboxWaitingText = Get-RuntimeStatusText -State ([pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 60; LinkageMode = 'Toolbox'; LinkagePhase = 'WaitingStable' })
  Assert-Equal $toolboxWaitingText '当前目标 15.5 W · CPU 上限 60% · 联动等待稳定' '工具箱联动等待时运行文案显示联动等待稳定'
  $manualText = Get-RuntimeStatusText -State ([pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 60; LinkageMode = 'Manual'; LinkagePhase = 'Manual' })
  Assert-Equal $manualText '当前目标 15.5 W · CPU 上限 60%' '纯手动模式运行文案保持原样'

  $fakeReading = [pscustomobject]@{
    DataQuality = 'Normal'
    DischargeWatts = 12.0; DischargeKnown = $true
    RemainingWh = 40.0; RemainingKnown = $true
    ChargePercent = 65.0; ChargeKnown = $true
    CpuLoad = 20.0; CpuLoadKnown = $true
    PowerOnline = $false; PowerOnlineKnown = $true
  }
  $null = Write-RunningStatus -Reading $fakeReading -AverageWatts 12.0 -TargetWatts 16.0 -Cap 18.0 -AutoAdjust $true -CurrentMax 60 -RecentSamples 6 -LinkageMode 'Toolbox' -LinkagePhase 'WaitingStable' -LinkageWaitReason '启动后等待显卡、显示参数和电源方案稳定'
  $statusContent = Get-Content -LiteralPath $StatusPath -Raw -Encoding UTF8
  Assert-True ($statusContent -match '运行模式：工具箱联动' -and $statusContent -match '联动状态：等待稳定（启动后等待显卡、显示参数和电源方案稳定）') '当前状态文件包含运行模式与联动等待状态'

  # 5. 联动让出恢复：保留外部方案、删除专用方案、清理状态/事务/请求文件
  Remove-Item -LiteralPath $StatePath, $TransactionPath, $StopPath, $LinkageRearmPath -Force -ErrorAction SilentlyContinue
  $tx = New-PowerTransaction -OriginalGuid $script:originalGuid -SaverGuid $script:saverGuid -Stage 'Active' -TransactionId 'test-yield-tx'
  Save-Transaction -Transaction $tx
  $yieldState = [pscustomobject]@{
    OriginalSchemeGuid = $script:originalGuid
    SaverSchemeGuid = $script:saverGuid
    CurrentMax = 60
    TargetWatts = 16.0
    MaximumTargetWatts = 18.0
    AutoAdjust = $true
    TransactionId = [string]$tx.TransactionId
    WorkerPid = 999999
    StartedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
  }
  Save-State -State $yieldState
  Write-AtomicTextFile -Path $StopPath -Content 'stop'
  Write-AtomicTextFile -Path $LinkageRearmPath -Content 'rearm'
  Restore-PowerSaving -Reason '工具箱联动让出：外部程序切换电源方案'
  Assert-Equal $script:mockActive $script:thirdGuid '联动让出后保留外部当前活动方案'
  Assert-True (-not $script:mockSchemes.ContainsKey($script:saverGuid)) '联动让出后删除专用动态省电方案'
  Assert-True (-not (Test-Path -LiteralPath $TransactionPath) -and -not (Test-Path -LiteralPath $StatePath)) '联动让出后清理事务与运行状态'
  Assert-True (-not (Test-Path -LiteralPath $StopPath) -and -not (Test-Path -LiteralPath $LinkageRearmPath)) '联动让出后清理停止与重新联动请求文件'
  $yieldStatus = Get-Content -LiteralPath $StatusPath -Raw -Encoding UTF8
  Assert-True ($yieldStatus -match '未运行' -and $yieldStatus -match '让出') '联动让出后状态文件写入未运行与原因'

  # 6. 重复 -On：工具箱联动写重新联动请求，纯手动保持原提示
  $script:acceptedWrites = New-Object 'System.Collections.Generic.List[string]'
  $originalWriteAtomicTextFile = (Get-Command Write-AtomicTextFile -CommandType Function).ScriptBlock
  function Test-IsAdministrator { return $true }
  function Enter-NamedMutex { param([string]$Name, [int]$TimeoutSeconds) return [pscustomobject]@{ Abandoned = $false; Name = $Name } }
  function Exit-NamedMutex { param($Lock) }
  function Get-WorkerHealth { param($State) return 'RunningHealthy' }
  function Test-NamedMutexHeld { param([string]$Name) return $true }
  function Read-State { return [pscustomobject]@{ WorkerPid = 4242; WorkerStartTimeUtc = '2026-12-18T00:00:00.0000000Z'; HeartbeatUtc = [DateTime]::UtcNow.ToString('o') } }
  function Read-Transaction { return $null }
  function Write-AtomicTextFile {
    param([string]$Path, [string]$Content)
    $script:acceptedWrites.Add($Path)
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
  }
  function Start-Process { param([string]$FilePath, [string[]]$ArgumentList = @(), [string]$WindowStyle = '', [switch]$PassThru) throw '重复-On不应启动新的worker进程' }

  $null = Save-LinkageSettingsFile -Path $LinkageSettingsPath -Mode 'Toolbox'
  Remove-Item -LiteralPath $LinkageRearmPath -Force -ErrorAction SilentlyContinue
  $toolboxOutputs = @(Enable-PowerSaving)
  $toolboxOutput = [string]$toolboxOutputs[-1]
  Assert-True ($toolboxOutput -match '重新等待环境稳定') '工具箱联动重复 -On 提示重新等待环境稳定'
  Assert-True (Test-Path -LiteralPath $LinkageRearmPath) '工具箱联动重复 -On 写入重新联动请求文件'
  Assert-True ($script:acceptedWrites.Contains($LinkageRearmPath)) '重新联动请求通过原子写入'

  $null = Save-LinkageSettingsFile -Path $LinkageSettingsPath -Mode 'Manual'
  Remove-Item -LiteralPath $LinkageRearmPath -Force -ErrorAction SilentlyContinue
  $manualOutputs = @(Enable-PowerSaving)
  $manualOutput = [string]$manualOutputs[-1]
  Assert-Equal $manualOutput '动态省电已经在运行。' '纯手动模式重复 -On 保持原有提示'
  Assert-True (-not (Test-Path -LiteralPath $LinkageRearmPath)) '纯手动模式重复 -On 不写重新联动请求'

  Write-Output ('完成，共 ' + $script:testFailures.Count + ' 项失败。')
}
finally {
  Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:testFailures.Count -gt 0) {
  [Environment]::Exit(1)
}