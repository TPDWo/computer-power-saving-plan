# 测试轮询开销.ps1
# 使用临时目录和模拟 powercfg，验证心跳节流、状态文件去重、活动方案检查节流、
# 目标计算缓存、状态文本去重和轻量 CPU 上限更新。
# 不触碰正式状态、日志和真实电源方案。

$ErrorActionPreference = 'Stop'
$projectDir = Split-Path -Parent $PSScriptRoot
$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ('BatterySaverPollingTest_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
$env:POWER_SAVING_PLAN_DATA_ROOT = $tempDir
$null = . (Join-Path $projectDir 'PowerSavingWorker.ps1')

$StatePath = Join-Path $tempDir 'state.json'
$LogDir = Join-Path $tempDir 'logs'
$LogPath = Join-Path $LogDir 'power-saving.log'
$OldLogPath = Join-Path $LogDir 'power-saving.old.log'
$StatusPath = Join-Path $LogDir 'current-status.txt'
$script:testFailures = New-Object 'System.Collections.Generic.List[string]'
$script:stateSaveCount = 0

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

function Get-TestUtcText {
  param([object]$Value)
  if ($Value -is [DateTime]) { return ([DateTime]$Value).ToUniversalTime().ToString('o') }
  return [string]$Value
}

function Save-State {
  param([object]$State)
  $script:stateSaveCount += 1
  Write-AtomicJsonFile -Path $StatePath -Object $State
}

try {
  # 1. 状态快照忽略心跳；内容不变且心跳未到 10 秒时不写，心跳到期或内容变化时立即写
  $t0 = [DateTime]::UtcNow
  $state = [pscustomobject]@{
    OriginalSchemeGuid = '11111111-1111-4111-8111-111111111111'
    SaverSchemeGuid = '22222222-2222-4222-8222-222222222222'
    CurrentMax = 60
    TargetWatts = 15.5
    MaximumTargetWatts = 18.0
    AutoAdjust = $true
    HeartbeatUtc = $t0.ToString('o')
  }
  $baseSignature = Get-StateContentSignature -State $state
  $changedHeartbeat = $state | ConvertTo-Json | ConvertFrom-Json
  $changedHeartbeat.HeartbeatUtc = $t0.AddSeconds(5).ToString('o')
  Assert-Equal (Get-StateContentSignature -State $changedHeartbeat) $baseSignature '心跳时间不参与状态内容签名'

  $result = Save-WorkerStateWhenNeeded -State $state -LastSignature '' -LastWriteUtc ([DateTime]::MinValue) -NowUtc $t0 -HeartbeatIntervalSeconds 10
  Assert-True $result.Written '首次状态写入应执行'
  Assert-Equal $script:stateSaveCount 1 '首次状态写入次数应为 1'
  Assert-True (Test-Path -LiteralPath $StatePath) '首次状态写入应生成状态文件'
  $saved = Read-State
  Assert-Equal (Get-TestUtcText $saved.HeartbeatUtc) $t0.ToString('o') '首次状态心跳时间错误'

  $signature = $result.Signature
  $lastWrite = $result.LastWriteUtc
  $result = Save-WorkerStateWhenNeeded -State $state -LastSignature $signature -LastWriteUtc $lastWrite -NowUtc $t0.AddSeconds(5) -HeartbeatIntervalSeconds 10
  Assert-True (-not $result.Written) '5 秒内内容未变化时不应重复写状态文件'
  Assert-Equal $script:stateSaveCount 1 '5 秒内状态写入次数不应增加'

  $result = Save-WorkerStateWhenNeeded -State $state -LastSignature $signature -LastWriteUtc $lastWrite -NowUtc $t0.AddSeconds(10) -HeartbeatIntervalSeconds 10
  Assert-True $result.Written '心跳满 10 秒应写入状态文件'
  Assert-Equal $script:stateSaveCount 2 '心跳到期后状态写入次数应增加'
  $saved = Read-State
  Assert-Equal (Get-TestUtcText $saved.HeartbeatUtc) $t0.AddSeconds(10).ToString('o') '心跳到期后心跳时间错误'
  $signature = $result.Signature
  $lastWrite = $result.LastWriteUtc

  $state.CurrentMax = 55
  $result = Save-WorkerStateWhenNeeded -State $state -LastSignature $signature -LastWriteUtc $lastWrite -NowUtc $t0.AddSeconds(15) -HeartbeatIntervalSeconds 10
  Assert-True $result.Written '控制内容变化时应立即写状态文件，不等待心跳周期'
  Assert-Equal $script:stateSaveCount 3 '内容变化后状态写入次数应增加'
  $saved = Read-State
  Assert-Equal $saved.CurrentMax 55 '内容变化后状态文件中的 CPU 上限错误'
  $signature = $result.Signature
  $lastWrite = $result.LastWriteUtc

  $result = Save-WorkerStateWhenNeeded -State $state -LastSignature $signature -LastWriteUtc $lastWrite -NowUtc $t0.AddSeconds(20) -HeartbeatIntervalSeconds 10
  Assert-True (-not $result.Written) '内容未变化且未满 10 秒时再次跳过写入'
  Assert-Equal $script:stateSaveCount 3 '再次跳过写入不应增加写入次数'

  $result = Save-WorkerStateWhenNeeded -State $state -LastSignature $signature -LastWriteUtc $lastWrite -NowUtc $t0.AddSeconds(25) -HeartbeatIntervalSeconds 10
  Assert-True $result.Written '距上次写入满 10 秒后再次写心跳'
  Assert-Equal $script:stateSaveCount 4 '心跳周期写入次数错误'
  $tempFiles = @(Get-ChildItem -LiteralPath $tempDir -Filter 'state.json.tmp.*' -Force -ErrorAction SilentlyContinue)
  Assert-Equal $tempFiles.Count 0 '状态写入后没有临时文件残留'

  # 2. 目标计算按输入缓存复用
  $cache = @{}
  $reading = [pscustomobject]@{ DischargeWatts = 12.3; RemainingWh = 40.0; ChargePercent = 50; CpuLoad = 30 }
  $cachedValue = Get-CachedDynamicTarget -Cache $cache -Reading $reading -Cap 18.0 -AutoAdjust $true
  $directValue = Get-DynamicTarget -ChargePercent 50 -CpuLoad 30 -Cap 18.0 -AutoAdjust $true
  Assert-Equal $cachedValue $directValue '缓存目标值与直接计算结果一致'
  Assert-True $cache.ContainsKey('Key') '目标缓存应记录输入组合键'
  $cache['Value'] = 99.5
  $sameInputValue = Get-CachedDynamicTarget -Cache $cache -Reading $reading -Cap 18.0 -AutoAdjust $true
  Assert-Equal $sameInputValue 99.5 '输入未变化时应直接复用缓存值'
  $reading.CpuLoad = 80
  $newInputValue = Get-CachedDynamicTarget -Cache $cache -Reading $reading -Cap 18.0 -AutoAdjust $true
  $directNewValue = Get-DynamicTarget -ChargePercent 50 -CpuLoad 80 -Cap 18.0 -AutoAdjust $true
  Assert-Equal $newInputValue $directNewValue '输入变化后应重新计算目标值'
  Assert-Equal $newInputValue 18 '高负载下的目标值应等于软上限'

  # 3. 活动方案检查按 30 秒节流，配置变化时强制检查
  $checkTime = [DateTime]::UtcNow
  Assert-True (-not (Test-SchemeCheckDue -NowUtc $checkTime -LastCheckUtc $checkTime -IntervalSeconds 30)) '同一时刻不应重复检查活动方案'
  Assert-True (-not (Test-SchemeCheckDue -NowUtc $checkTime.AddSeconds(29) -LastCheckUtc $checkTime -IntervalSeconds 30)) '未满 30 秒不应检查活动方案'
  Assert-True (Test-SchemeCheckDue -NowUtc $checkTime.AddSeconds(30) -LastCheckUtc $checkTime -IntervalSeconds 30) '满 30 秒应检查活动方案'
  Assert-True (Test-SchemeCheckDue -NowUtc $checkTime.AddSeconds(1) -LastCheckUtc $checkTime -Force -IntervalSeconds 30) '配置变化应强制检查活动方案'
  Assert-True (Test-SchemeCheckDue -NowUtc $checkTime -LastCheckUtc ([DateTime]::MinValue) -IntervalSeconds 30) '首次检查应执行'

  # 4. 状态文本内容不变时不重写，变化时重写，空闲状态会清理缓存
  $statusReading = [pscustomobject]@{ DischargeWatts = 12.3; RemainingWh = 40.0; ChargePercent = 66; CpuLoad = 35 }
  $wrote = Write-RunningStatus -Reading $statusReading -AverageWatts 12.3 -TargetWatts 15.5 -Cap 18 -AutoAdjust $true -CurrentMax 45
  Assert-True $wrote '首次运行状态文本应写入'
  $firstStatusText = Get-Content -LiteralPath $StatusPath -Raw -Encoding UTF8
  $firstWriteTime = (Get-Item -LiteralPath $StatusPath).LastWriteTimeUtc

  Start-Sleep -Milliseconds 1200
  $wrote = Write-RunningStatus -Reading $statusReading -AverageWatts 12.3 -TargetWatts 15.5 -Cap 18 -AutoAdjust $true -CurrentMax 45
  Assert-True (-not $wrote) '运行状态正文完全相同时不应重写状态文本'
  $secondStatusText = Get-Content -LiteralPath $StatusPath -Raw -Encoding UTF8
  $secondWriteTime = (Get-Item -LiteralPath $StatusPath).LastWriteTimeUtc
  Assert-Equal $secondStatusText $firstStatusText '跳过写入时状态文本内容保持不变'
  Assert-Equal $secondWriteTime $firstWriteTime '跳过写入时状态文本更新时间保持不变'

  $wrote = Write-RunningStatus -Reading $statusReading -AverageWatts 12.3 -TargetWatts 15.5 -Cap 18 -AutoAdjust $true -CurrentMax 40
  Assert-True $wrote '运行状态正文变化时应重写状态文本'
  $thirdStatusText = Get-Content -LiteralPath $StatusPath -Raw -Encoding UTF8
  Assert-True ($thirdStatusText -match 'CPU最大状态：40%') '状态文本变化后应包含新的 CPU 上限'

  Write-IdleStatus -Reason '轮询开销测试'
  $idleText = Get-Content -LiteralPath $StatusPath -Raw -Encoding UTF8
  Assert-True ($idleText -match '状态：未运行') '空闲状态应正常写入'
  $wrote = Write-RunningStatus -Reading $statusReading -AverageWatts 12.3 -TargetWatts 15.5 -Cap 18 -AutoAdjust $true -CurrentMax 40
  Assert-True $wrote '空闲状态清理缓存后，相同运行正文应重新写入'
  $tempFiles = @(Get-ChildItem -LiteralPath $LogDir -Filter 'current-status.txt.tmp.*' -Force -ErrorAction SilentlyContinue)
  Assert-Equal $tempFiles.Count 0 '状态文本写入后没有临时文件残留'

  # 5. 轻量 CPU 上限更新只写 AC/DC 的 PROCTHROTTLEMAX 两项，不重写其他项或 setactive
  $script:powercfgCalls = New-Object 'System.Collections.Generic.List[string]'
  $script:powercfgFail = $false
  $hadPowercfgFunction = Test-Path Function:\powercfg
  function powercfg {
    $script:powercfgCalls.Add(($args -join ' '))
    if ($script:powercfgFail) { $global:LASTEXITCODE = 1 } else { $global:LASTEXITCODE = 0 }
  }
  try {
    $saverGuid = '22222222-2222-4222-8222-222222222222'
    Set-SaverCpuLimit -SaverGuid $saverGuid -MaxCpu 45
    Assert-Equal $script:powercfgCalls.Count 2 '轻量 CPU 上限更新应只调用两次 powercfg'
    Assert-True ($script:powercfgCalls[0] -match "^/setacvalueindex $saverGuid SUB_PROCESSOR PROCTHROTTLEMAX 45$") '应更新 AC 的 PROCTHROTTLEMAX'
    Assert-True ($script:powercfgCalls[1] -match "^/setdcvalueindex $saverGuid SUB_PROCESSOR PROCTHROTTLEMAX 45$") '应更新 DC 的 PROCTHROTTLEMAX'
    $joinedCalls = $script:powercfgCalls -join "`n"
    Assert-True ($joinedCalls -notmatch 'setactive') '轻量 CPU 更新不应重复调用 setactive'
    Assert-True ($joinedCalls -notmatch 'PROCTHROTTLEMIN') '轻量 CPU 更新不应重复写入最小 CPU 状态'
    Assert-True ($joinedCalls -notmatch 'PERFBOOSTMODE|PERFEPP') '轻量 CPU 更新不应重复写入睿频或 EPP'

    $script:powercfgFail = $true
    $failed = $false
    try { Set-SaverCpuLimit -SaverGuid $saverGuid -MaxCpu 40 }
    catch { $failed = $true }
    Assert-True $failed '轻量 CPU 上限更新失败时应抛出异常'
  }
  finally {
    if (-not $hadPowercfgFunction) {
      Remove-Item -Path Function:\powercfg -Force -ErrorAction SilentlyContinue
    }
  }
}
finally {
  Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:testFailures.Count -gt 0) {
  throw ("轮询开销测试失败：" + ($script:testFailures -join '；'))
}
Write-Output '轮询开销测试全部通过：状态心跳节流与内容写入、目标缓存复用、活动方案检查节流、状态文本去重和轻量 powercfg 更新正常。'