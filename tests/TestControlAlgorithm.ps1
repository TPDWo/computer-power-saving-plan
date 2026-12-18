# 测试ControlAlgorithm.ps1
# 覆盖第 9 项：目标滞回、三档下降、连续恢复确认、稳定 CPU 上限记忆、
# 扰动等待、基础功耗超限只提示一次、独显签名、状态文案和回放对比。
# 不触碰正式配置、运行状态、日志和真实电源方案。

$ErrorActionPreference = 'Stop'
$projectDir = Split-Path -Parent $PSScriptRoot
$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ('BatterySaverControlTest_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
$env:POWER_SAVING_PLAN_DATA_ROOT = $tempDir
$null = . (Join-Path $projectDir 'PowerSavingWorker.ps1')

$StatePath = Join-Path $tempDir 'state.json'
$ControlMemoryPath = Join-Path $tempDir 'control-memory.json'
$LogDir = Join-Path $tempDir 'logs'
$LogPath = Join-Path $LogDir 'power-saving.log'
$OldLogPath = Join-Path $LogDir 'power-saving.old.log'
$StatusPath = Join-Path $LogDir 'current-status.txt'
$script:testFailures = New-Object 'System.Collections.Generic.List[string]'
$inv = [System.Globalization.CultureInfo]::InvariantCulture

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

function Assert-Near {
  param([double]$Actual, [double]$Expected, [double]$Tolerance, [string]$Message)
  if ([math]::Abs($Actual - $Expected) -gt $Tolerance) {
    $script:testFailures.Add(("{0} 实际=[{1}] 期望=[{2}]±{3}" -f $Message, $Actual, $Expected, $Tolerance))
    Write-Output ('失败：' + $Message + ' 实际=' + [string]$Actual + ' 期望=' + [string]$Expected)
  }
  else {
    Write-Output ('通过：' + $Message)
  }
}

function New-NodecisionState {
  return [pscustomobject]@{
    RecoveryStreak = 0
    StableStreak = 0
    FloorOverStreak = 0
    FloorClearStreak = 0
    BasePowerExceedsLimit = $false
    BasePowerExceededAtUtc = ''
    BasePowerAverageWatts = $null
    StabilizeUntilUtc = ''
    DisturbanceReason = ''
    LastAction = ''
    LastActionReason = ''
    LastCpuBefore = 0
    LastCpuAfter = 0
  }
}

function Add-ReplayRow {
  param(
    [System.Collections.Generic.List[string]]$Lines,
    [DateTime]$Time,
    [double]$Discharge,
    [double]$Charge,
    [double]$Load,
    [double]$Cap = 18.0
  )
  $ts = $Time.ToUniversalTime().ToString('o')
  $fields = @(
    $ts, 'Normal', '正常', 'False', 'True', '1',
    $Discharge.ToString('0.###', $inv), '40', $Charge.ToString('0.###', $inv), $Load.ToString('0.###', $inv),
    '', '0', '15.5', $Cap.ToString('0.##', $inv), '60', ''
  )
  $Lines.Add(($fields -join ','))
}

try {
  # 1. 目标滞回：电量 15/30/60 边界、负载 70/20 边界不来回跳动
  $hyst = New-ControlAlgorithmState
  Assert-Equal (Update-ControlTargetState -State $hyst -ChargePercent 61 -CpuLoad 30 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 16.5 '电量 61% 初始化到高档目标 16.5W'
  Assert-Equal $hyst.ChargeBand 'High' '电量初始化档位为 High'
  Assert-Equal (Update-ControlTargetState -State $hyst -ChargePercent 59 -CpuLoad 30 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 15.5 '电量降到 59% 时高档降到中档'
  Assert-Equal (Update-ControlTargetState -State $hyst -ChargePercent 61 -CpuLoad 30 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 15.5 '电量回到 61% 未到 62% 时仍保持中档'
  Assert-Equal (Update-ControlTargetState -State $hyst -ChargePercent 62 -CpuLoad 30 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 16.5 '电量达到 62% 才回到高档'

  Assert-Equal (Update-ControlTargetState -State $hyst -ChargePercent 31 -CpuLoad 30 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 15.5 '电量 31% 仍属中档'
  Assert-Equal (Update-ControlTargetState -State $hyst -ChargePercent 29 -CpuLoad 30 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 14 '电量降到 29% 时中档降到低档'
  Assert-Equal (Update-ControlTargetState -State $hyst -ChargePercent 31 -CpuLoad 30 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 14 '电量回到 31% 未到 32% 时保持低档'
  Assert-Equal (Update-ControlTargetState -State $hyst -ChargePercent 32 -CpuLoad 30 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 15.5 '电量达到 32% 才回到中档'
  Assert-Equal (Update-ControlTargetState -State $hyst -ChargePercent 14 -CpuLoad 30 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 12 '电量降到 14% 时进入极低档'
  Assert-Equal (Update-ControlTargetState -State $hyst -ChargePercent 16 -CpuLoad 30 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 12 '电量回到 16% 未到 17% 时保持极低档'
  Assert-Equal (Update-ControlTargetState -State $hyst -ChargePercent 17 -CpuLoad 30 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 14 '电量达到 17% 才回到低档'

  $loadHyst = New-ControlAlgorithmState
  Assert-Equal (Update-ControlTargetState -State $loadHyst -ChargePercent 50 -CpuLoad 70 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 18 '负载 70% 进入高负载档，目标等于软上限'
  Assert-Equal $loadHyst.LoadBand 'High' '负载初始化档位为 High'
  Assert-Equal (Update-ControlTargetState -State $loadHyst -ChargePercent 50 -CpuLoad 66 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 18 '负载 66% 未低于 65% 时保持高负载档'
  Assert-Equal (Update-ControlTargetState -State $loadHyst -ChargePercent 50 -CpuLoad 64 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 15.5 '负载低于 65% 才退出高负载档'
  Assert-Equal (Update-ControlTargetState -State $loadHyst -ChargePercent 50 -CpuLoad 69 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 15.5 '负载回到 69% 未到 70% 时保持普通档'
  Assert-Equal (Update-ControlTargetState -State $loadHyst -ChargePercent 50 -CpuLoad 70 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 18 '负载达到 70% 才重新进入高负载档'

  $lowLoad = New-ControlAlgorithmState
  Assert-Equal (Update-ControlTargetState -State $lowLoad -ChargePercent 50 -CpuLoad 20 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 14.5 '低负载 20% 进入低负载档'
  Assert-Equal (Update-ControlTargetState -State $lowLoad -ChargePercent 50 -CpuLoad 24 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 14.5 '负载 24% 未超过 25% 时保持低负载档'
  Assert-Equal (Update-ControlTargetState -State $lowLoad -ChargePercent 50 -CpuLoad 26 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 15.5 '负载超过 25% 才退出低负载档'
  Assert-Equal (Update-ControlTargetState -State $lowLoad -ChargePercent 50 -CpuLoad 25 -Cap 18 -AutoAdjust $true -DataQuality 'Normal') 15.5 '负载回到 25% 未达到低负载进入条件'

  Assert-Equal (Update-ControlTargetState -State $hyst -ChargePercent 50 -CpuLoad 30 -Cap 18 -AutoAdjust $true -DataQuality 'PluggedNoDischarge') 15.5 '非正常质量使用中性目标 15.5W'
  Assert-Equal $hyst.ChargeBand '' '非正常质量清空电量档位'
  Assert-Equal (Update-ControlTargetState -State $hyst -ChargePercent 50 -CpuLoad 30 -Cap 18 -AutoAdjust $false -DataQuality 'Normal') 18 '自动调节关闭时目标等于软上限'
  Assert-Equal $hyst.LoadBand '' '自动调节关闭时清空负载档位'

  # 2. 快速降载：大幅 -10、超标 -5、接近目标 -3，且不低于 20%
  $downState = New-NodecisionState
  $d1 = Get-ControlAdjustmentDecision -State $downState -AverageWatts 17.6 -LoadValue 40 -TargetWatts 15.5 -Cap 18 -CurrentMax 60 -NowUtc ([DateTime]::UtcNow)
  Assert-Equal $d1.NewCpu 50 '大幅超标时下降 10 个百分点'
  Assert-Equal $d1.Action 'SevereReduce' '大幅超标动作标识正确'
  $downState = New-NodecisionState
  $d2 = Get-ControlAdjustmentDecision -State $downState -AverageWatts 16.4 -LoadValue 40 -TargetWatts 15.5 -Cap 18 -CurrentMax 60 -NowUtc ([DateTime]::UtcNow)
  Assert-Equal $d2.NewCpu 55 '中等超标时下降 5 个百分点'
  Assert-Equal $d2.Action 'Reduce' '中等超标动作标识正确'
  $downState = New-NodecisionState
  $d3 = Get-ControlAdjustmentDecision -State $downState -AverageWatts 15.9 -LoadValue 40 -TargetWatts 15.5 -Cap 18 -CurrentMax 60 -NowUtc ([DateTime]::UtcNow)
  Assert-Equal $d3.NewCpu 57 '接近目标但超标时下降 3 个百分点'
  Assert-Equal $d3.Action 'NearReduce' '接近目标动作标识正确'
  $downState = New-NodecisionState
  $d4 = Get-ControlAdjustmentDecision -State $downState -AverageWatts 18.6 -LoadValue 40 -TargetWatts 15.5 -Cap 18 -CurrentMax 22 -NowUtc ([DateTime]::UtcNow)
  Assert-Equal $d4.NewCpu 20 '下降步长被安全下限 20% 截断'
  $downState = New-NodecisionState
  $d5 = Get-ControlAdjustmentDecision -State $downState -AverageWatts 15.0 -LoadValue 40 -TargetWatts 15.5 -Cap 18 -CurrentMax 60 -NowUtc ([DateTime]::UtcNow)
  Assert-Equal $d5.NewCpu 60 '保持区间内不调整 CPU 上限'
  Assert-Equal $d5.Action 'Hold' '保持区间动作标识正确'

  # 3. 缓慢恢复：连续 2 个周期满足才 +5，中途打断清零
  $recState = New-NodecisionState
  $r1 = Get-ControlAdjustmentDecision -State $recState -AverageWatts 13.0 -LoadValue 60 -TargetWatts 15.5 -Cap 18 -CurrentMax 50 -NowUtc ([DateTime]::UtcNow)
  Assert-Equal $r1.NewCpu 50 '恢复第 1 个周期保持 CPU 上限'
  Assert-Equal $r1.Action 'RecoveryPending' '恢复第 1 个周期处于待确认状态'
  $r2 = Get-ControlAdjustmentDecision -State $recState -AverageWatts 13.0 -LoadValue 60 -TargetWatts 15.5 -Cap 18 -CurrentMax 50 -NowUtc ([DateTime]::UtcNow)
  Assert-Equal $r2.NewCpu 55 '连续 2 个周期满足后上升 5 个百分点'
  Assert-Equal $r2.Action 'Recover' '连续满足动作标识正确'
  $r3 = Get-ControlAdjustmentDecision -State $recState -AverageWatts 13.0 -LoadValue 60 -TargetWatts 15.5 -Cap 18 -CurrentMax 55 -NowUtc ([DateTime]::UtcNow)
  Assert-Equal $r3.NewCpu 55 '恢复后需重新累计 2 个周期'
  Assert-Equal $r3.RecoveryStreak 1 '恢复计数从 1 重新开始'
  $r4 = Get-ControlAdjustmentDecision -State $recState -AverageWatts 15.0 -LoadValue 60 -TargetWatts 15.5 -Cap 18 -CurrentMax 55 -NowUtc ([DateTime]::UtcNow)
  Assert-Equal $r4.Action 'Hold' '中途不满足恢复条件转为保持'
  $r5 = Get-ControlAdjustmentDecision -State $recState -AverageWatts 13.0 -LoadValue 60 -TargetWatts 15.5 -Cap 18 -CurrentMax 55 -NowUtc ([DateTime]::UtcNow)
  Assert-Equal $r5.NewCpu 55 '中断后再次满足只算第 1 个周期'
  Assert-Equal $r5.RecoveryStreak 1 '中断后恢复计数已清零'
  $recMaxState = New-NodecisionState
  $null = Get-ControlAdjustmentDecision -State $recMaxState -AverageWatts 13.0 -LoadValue 60 -TargetWatts 15.5 -Cap 18 -CurrentMax 88 -NowUtc ([DateTime]::UtcNow)
  $rMax = Get-ControlAdjustmentDecision -State $recMaxState -AverageWatts 13.0 -LoadValue 60 -TargetWatts 15.5 -Cap 18 -CurrentMax 88 -NowUtc ([DateTime]::UtcNow)
  Assert-Equal $rMax.NewCpu 90 '恢复步长被最大上限 90% 截断'

  # 4. 扰动重置、60 秒稳定等待和过期清理
  $distState = New-ControlAlgorithmState
  $distState.ChargeBand = 'High'
  $distState.LoadBand = 'High'
  $distState.RecoveryStreak = 1
  $distState.StableStreak = 1
  $distState.FloorOverStreak = 2
  $distState.BasePowerExceedsLimit = $true
  $t0 = [DateTime]::UtcNow
  Reset-ControlDisturbance -State $distState -Reason '配置变化' -NowUtc $t0 -WaitSeconds 60
  Assert-Equal $distState.ChargeBand '' '扰动后清空电量档位'
  Assert-Equal $distState.LoadBand '' '扰动后清空负载档位'
  Assert-Equal $distState.BasePowerExceedsLimit $false '扰动后解除基础功耗超限标记'
  Assert-True (Test-ControlStabilizing -State $distState -NowUtc $t0.AddSeconds(30)) '扰动后 30 秒仍处于稳定等待期'
  Assert-True (Test-ControlStabilizing -State $distState -NowUtc $t0.AddSeconds(59)) '扰动后 59 秒仍处于稳定等待期'
  Assert-True (-not (Test-ControlStabilizing -State $distState -NowUtc $t0.AddSeconds(60))) '扰动后满 60 秒等待期结束'
  $stWait = Get-ControlAdjustmentDecision -State $distState -AverageWatts 19.0 -LoadValue 80 -TargetWatts 15.5 -Cap 18 -CurrentMax 50 -NowUtc $t0.AddSeconds(30)
  Assert-Equal $stWait.Action 'Stabilize' '稳定等待期内不调整 CPU 上限'
  Assert-Equal $stWait.NewCpu 50 '稳定等待期内保持 CPU 上限'
  $stDone = Get-ControlAdjustmentDecision -State $distState -AverageWatts 19.0 -LoadValue 80 -TargetWatts 15.5 -Cap 18 -CurrentMax 50 -NowUtc $t0.AddSeconds(60)
  Assert-Equal $stDone.Action 'SevereReduce' '稳定等待期结束后恢复反馈调节'
  Assert-Equal $distState.StabilizeUntilUtc '' '等待期结束后清除稳定截止时间'

  # 5. 稳定 CPU 上限记忆：保存、条件复用、过期/不匹配拒绝、损坏兼容
  $memTime = [DateTime]::UtcNow
  Write-ControlAlgorithmMemory -Path $ControlMemoryPath -CpuMax 35 -Cap 18.0 -Target 15.5 -NowUtc $memTime
  $mem = Read-ControlAlgorithmMemory -Path $ControlMemoryPath
  Assert-True ($null -ne $mem) '稳定上限记忆可读取'
  Assert-Equal $mem.LastStableCpuMax 35 '稳定上限记忆 CPU 值正确'
  $checkOk = Test-ControlMemoryReusable -Memory $mem -Cap 18.0 -Target 16.0 -AutoAdjust $true -NowUtc $memTime.AddHours(1)
  Assert-True ([bool]$checkOk.Reusable) '同软上限、目标相差 0.5W、24 小时内可复用'
  Assert-Equal $checkOk.CpuMax 35 '可复用记忆返回记录的 CPU 上限'
  Assert-True (-not [bool](Test-ControlMemoryReusable -Memory $mem -Cap 18.0 -Target 15.5 -AutoAdjust $false -NowUtc $memTime.AddHours(1)).Reusable) '自动调节关闭时拒绝复用'
  Assert-True (-not [bool](Test-ControlMemoryReusable -Memory $mem -Cap 19.0 -Target 15.5 -AutoAdjust $true -NowUtc $memTime.AddHours(1)).Reusable) '软上限不一致时拒绝复用'
  Assert-True (-not [bool](Test-ControlMemoryReusable -Memory $mem -Cap 18.0 -Target 17.0 -AutoAdjust $true -NowUtc $memTime.AddHours(1)).Reusable) '目标相差超过 1W 时拒绝复用'
  Assert-True (-not [bool](Test-ControlMemoryReusable -Memory $mem -Cap 18.0 -Target 15.5 -AutoAdjust $true -NowUtc $memTime.AddHours(24).AddMinutes(1)).Reusable) '超过 24 小时的记忆拒绝复用'
  Assert-True (-not [bool](Test-ControlMemoryReusable -Memory $mem -Cap 18.0 -Target 15.5 -AutoAdjust $true -NowUtc $memTime.AddMinutes(-10)).Reusable) '时间明显异常的记忆拒绝复用'
  $badMemory = [pscustomobject]@{ Version = 1; LastStableCpuMax = 15; StableAtUtc = $memTime.ToString('o'); CapWatts = 18.0; TargetWatts = 15.5 }
  Assert-True (-not [bool](Test-ControlMemoryReusable -Memory $badMemory -Cap 18.0 -Target 15.5 -AutoAdjust $true -NowUtc $memTime.AddMinutes(1)).Reusable) 'CPU 上限超出范围的记忆拒绝复用'
  Set-Content -LiteralPath $ControlMemoryPath -Value '{bad json' -Encoding UTF8
  Assert-True ($null -eq (Read-ControlAlgorithmMemory -Path $ControlMemoryPath)) '损坏的记忆文件返回空且不抛异常'

  # 稳定判定：连续 2 个无变化正常周期后触发保存，之后不重复触发，发生调整后重新计数
  $stableState = New-ControlAlgorithmState
  $s1 = Get-ControlAdjustmentDecision -State $stableState -AverageWatts 15.0 -LoadValue 40 -TargetWatts 15.5 -Cap 18 -CurrentMax 45 -NowUtc ($t0.AddMinutes(1))
  Assert-Equal $s1.NewlyStable $false '稳定第 1 个周期不触发保存'
  Assert-Equal $s1.StableStreak 1 '稳定计数为 1'
  $s2 = Get-ControlAdjustmentDecision -State $stableState -AverageWatts 15.0 -LoadValue 40 -TargetWatts 15.5 -Cap 18 -CurrentMax 45 -NowUtc ($t0.AddMinutes(2))
  Assert-Equal $s2.NewlyStable $true '连续 2 个周期无变化触发稳定保存'
  $s3 = Get-ControlAdjustmentDecision -State $stableState -AverageWatts 15.0 -LoadValue 40 -TargetWatts 15.5 -Cap 18 -CurrentMax 45 -NowUtc ($t0.AddMinutes(3))
  Assert-Equal $s3.NewlyStable $false '持续稳定不重复触发保存'
  Assert-Equal $s3.StableStreak 3 '持续稳定计数继续增加'
  $s4 = Get-ControlAdjustmentDecision -State $stableState -AverageWatts 18.0 -LoadValue 40 -TargetWatts 15.5 -Cap 18 -CurrentMax 45 -NowUtc ($t0.AddMinutes(4))
  Assert-Equal $s4.StableStreak 0 '发生 CPU 上限调整后稳定计数清零'

  # 6. 基础功耗超限：连续 3 个周期才标记，只提示一次，恢复条件满足后解除
  $floorState = New-ControlAlgorithmState
  $f1 = Get-ControlAdjustmentDecision -State $floorState -AverageWatts 18.5 -LoadValue 30 -TargetWatts 15.5 -Cap 18 -CurrentMax 20 -NowUtc $t0.AddMinutes(1)
  Assert-Equal $f1.FloorOverStreak 1 '下限超限第 1 个周期开始计数'
  Assert-Equal $f1.NotifyBasePower $false '第 1 个周期不提示'
  $f2 = Get-ControlAdjustmentDecision -State $floorState -AverageWatts 18.5 -LoadValue 30 -TargetWatts 15.5 -Cap 18 -CurrentMax 20 -NowUtc $t0.AddMinutes(2)
  Assert-Equal $f2.FloorOverStreak 2 '下限超限第 2 个周期继续计数'
  Assert-Equal $f2.NotifyBasePower $false '第 2 个周期不提示'
  $f3 = Get-ControlAdjustmentDecision -State $floorState -AverageWatts 18.5 -LoadValue 30 -TargetWatts 15.5 -Cap 18 -CurrentMax 20 -NowUtc $t0.AddMinutes(3)
  Assert-Equal $f3.FloorOverStreak 3 '下限超限第 3 个周期达到提示门槛'
  Assert-Equal $f3.NotifyBasePower $true '连续 3 个周期后提示一次'
  Assert-True ([bool]$f3.BasePowerExceedsLimit) '运行状态标记基础功耗超限'
  $f4 = Get-ControlAdjustmentDecision -State $floorState -AverageWatts 18.5 -LoadValue 30 -TargetWatts 15.5 -Cap 18 -CurrentMax 20 -NowUtc $t0.AddMinutes(4)
  Assert-Equal $f4.NotifyBasePower $false '同一连续超限阶段不重复提示'
  Assert-True ([bool]$f4.BasePowerExceedsLimit) '同一阶段保持超限标记'
  $f5 = Get-ControlAdjustmentDecision -State $floorState -AverageWatts 17.6 -LoadValue 30 -TargetWatts 15.5 -Cap 18 -CurrentMax 20 -NowUtc $t0.AddMinutes(5)
  Assert-True ([bool]$f5.BasePowerExceedsLimit) '低于软上限首周期未满 2 次时暂不解除'
  $f6 = Get-ControlAdjustmentDecision -State $floorState -AverageWatts 17.6 -LoadValue 30 -TargetWatts 15.5 -Cap 18 -CurrentMax 20 -NowUtc $t0.AddMinutes(6)
  Assert-Equal $f6.BasePowerCleared $true '连续 2 个周期低于软上限 0.3W 后解除超限标记'
  Assert-True (-not [bool]$f6.BasePowerExceedsLimit) '解除后状态标记为 false'
  $f7 = Get-ControlAdjustmentDecision -State $floorState -AverageWatts 18.5 -LoadValue 30 -TargetWatts 15.5 -Cap 18 -CurrentMax 20 -NowUtc $t0.AddMinutes(7)
  $f8 = Get-ControlAdjustmentDecision -State $floorState -AverageWatts 18.5 -LoadValue 30 -TargetWatts 15.5 -Cap 18 -CurrentMax 20 -NowUtc $t0.AddMinutes(8)
  $f9 = Get-ControlAdjustmentDecision -State $floorState -AverageWatts 18.5 -LoadValue 30 -TargetWatts 15.5 -Cap 18 -CurrentMax 20 -NowUtc $t0.AddMinutes(9)
  Assert-Equal $f9.NotifyBasePower $true '解除后再次连续超限可以重新提示一次'
  $floorRecover = New-ControlAlgorithmState
  $null = Get-ControlAdjustmentDecision -State $floorRecover -AverageWatts 18.5 -LoadValue 30 -TargetWatts 15.5 -Cap 18 -CurrentMax 20 -NowUtc $t0.AddMinutes(1)
  $null = Get-ControlAdjustmentDecision -State $floorRecover -AverageWatts 18.5 -LoadValue 30 -TargetWatts 15.5 -Cap 18 -CurrentMax 20 -NowUtc $t0.AddMinutes(2)
  $null = Get-ControlAdjustmentDecision -State $floorRecover -AverageWatts 18.5 -LoadValue 30 -TargetWatts 15.5 -Cap 18 -CurrentMax 20 -NowUtc $t0.AddMinutes(3)
  $null = Get-ControlAdjustmentDecision -State $floorRecover -AverageWatts 12.0 -LoadValue 60 -TargetWatts 15.5 -Cap 18 -CurrentMax 20 -NowUtc $t0.AddMinutes(4)
  $fr = Get-ControlAdjustmentDecision -State $floorRecover -AverageWatts 12.0 -LoadValue 60 -TargetWatts 15.5 -Cap 18 -CurrentMax 20 -NowUtc $t0.AddMinutes(5)
  Assert-Equal $fr.NewCpu 25 '下限处连续 2 个周期满足恢复条件后上升 5 个百分点'
  Assert-Equal $fr.BasePowerCleared $true '离开下限恢复时解除基础功耗超限标记'

  # 7. 独显状态签名：已知变化才变化，查询失败返回空，基础显示适配器被忽略
  $script:gpuMode = 'ok'
  $script:gpuDevices = @(
    [pscustomobject]@{ Name = 'Intel(R) UHD Graphics'; PNPDeviceID = 'PCI\\VEN_8086'; Status = 'OK'; ConfigManagerErrorCode = 0; Availability = 3 },
    [pscustomobject]@{ Name = 'NVIDIA GeForce RTX'; PNPDeviceID = 'PCI\\VEN_10DE'; Status = 'OK'; ConfigManagerErrorCode = 0; Availability = 3 }
  )
  $hadCim = Test-Path Function:\Get-CimInstance
  $oldCimBody = $null
  if ($hadCim) { $oldCimBody = (Get-Item Function:\Get-CimInstance).ScriptBlock }
  function Get-CimInstance {
    param([string]$ClassName, [string]$ErrorAction)
    if ($script:gpuMode -eq 'fail') { throw '模拟 GPU 查询失败' }
    return $script:gpuDevices
  }
  try {
    $sig1 = Get-GpuStateSignature
    $sig2 = Get-GpuStateSignature
    Assert-True (-not [string]::IsNullOrWhiteSpace($sig1)) '可读取独显状态签名'
    Assert-Equal $sig1 $sig2 '独显状态未变化时签名稳定'
    $script:gpuDevices = @(
      [pscustomobject]@{ Name = 'Intel(R) UHD Graphics'; PNPDeviceID = 'PCI\\VEN_8086'; Status = 'OK'; ConfigManagerErrorCode = 0; Availability = 3 }
    )
    $sig3 = Get-GpuStateSignature
    Assert-True ($sig3 -ne $sig1) '独显消失后签名变化'
    $script:gpuMode = 'fail'
    Assert-True ($null -eq (Get-GpuStateSignature)) '独显查询失败返回空而不是伪造变化'
    $script:gpuMode = 'ok'
    $script:gpuDevices = @(
      [pscustomobject]@{ Name = 'Microsoft Basic Display Adapter'; PNPDeviceID = 'PCI\\VEN_0000'; Status = 'OK'; ConfigManagerErrorCode = 0; Availability = 3 }
    )
    Assert-Equal (Get-GpuStateSignature) 'none' '仅基础显示适配器时返回 none 签名'
  }
  finally {
    if ($hadCim) { Set-Item -Path Function:\Get-CimInstance -Value $oldCimBody }
    else { Remove-Item -Path Function:\Get-CimInstance -Force -ErrorAction SilentlyContinue }
  }

  # 8. 状态文案后缀和当前状态文本基础功耗行
  $normalRuntime = Get-RuntimeStatusText -State ([pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 60 })
  Assert-Equal $normalRuntime '当前目标 15.5 W · CPU 上限 60%' '正常状态托盘文案保持兼容'
  $baseRuntime = Get-RuntimeStatusText -State ([pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 20; BasePowerExceedsLimit = $true })
  Assert-Equal $baseRuntime '当前目标 15.5 W · CPU 上限 20% · 基础功耗超限' '基础功耗超限追加托盘后缀'
  $comboRuntime = Get-RuntimeStatusText -State ([pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 20; DataQuality = 'Unavailable'; DataQualitySuffix = '传感器不可用，暂不调节'; BasePowerExceedsLimit = $true })
  Assert-Equal $comboRuntime '当前目标 15.5 W · CPU 上限 20% · 传感器不可用，暂不调节 · 基础功耗超限' '异常质量与基础功耗超限后缀可组合'
  $statusReading = [pscustomobject]@{ DischargeWatts = 18.5; RemainingWh = 40.0; ChargePercent = 66; CpuLoad = 30; DataQuality = 'Normal'; DischargeKnown = $true; RemainingKnown = $true; ChargeKnown = $true; CpuLoadKnown = $true; PowerOnline = $false; PowerOnlineKnown = $true }
  $wrote = Write-RunningStatus -Reading $statusReading -AverageWatts 18.5 -TargetWatts 15.5 -Cap 18 -AutoAdjust $true -CurrentMax 20 -RecentSamples 6 -BasePowerExceedsLimit $true
  Assert-True $wrote '基础功耗超限状态文本应写入'
  $statusText = Get-Content -LiteralPath $StatusPath -Raw -Encoding UTF8
  Assert-True ($statusText -match '基础功耗：已超过软上限') '当前状态文本包含基础功耗超限标记'
  $wroteNormal = Write-RunningStatus -Reading $statusReading -AverageWatts 18.5 -TargetWatts 15.5 -Cap 18 -AutoAdjust $true -CurrentMax 20 -RecentSamples 6
  Assert-True $wroteNormal '基础功耗超限解除后状态文本应重写'
  $statusTextNormal = Get-Content -LiteralPath $StatusPath -Raw -Encoding UTF8
  Assert-True ($statusTextNormal -notmatch '基础功耗：已超过软上限') '解除后当前状态文本移除基础功耗超限标记'

  # 9. 回放脚本：滞回场景验证减少无谓下限停留，恢复场景验证高负载恢复速度
  $fixtureA = Join-Path $tempDir '滞回场景.csv'
  $linesA = New-Object 'System.Collections.Generic.List[string]'
  $linesA.Add('TimestampUtc,DataQuality,DataQualityText,PowerOnline,PowerOnlineKnown,BatteryCount,DischargeWatts,RemainingWh,ChargePercent,CpuLoad,AverageWatts,RecentSamples,TargetWatts,CapWatts,CurrentMax,MissingFields')
  $t = [DateTime]::UtcNow.Date.AddHours(1)
  for ($i = 0; $i -le 102; $i++) {
    $load = if ($i -lt 6) { 71 } else { 69 }
    Add-ReplayRow -Lines $linesA -Time $t.AddSeconds($i * 5) -Discharge 17.2 -Charge 80 -Load $load -Cap 18
  }
  [System.IO.File]::WriteAllLines($fixtureA, $linesA.ToArray(), (New-Object System.Text.UTF8Encoding($true)))
  $replayScript = Join-Path $PSScriptRoot 'ReplayControlAlgorithm.ps1'
  $reportA = & $replayScript -Path $fixtureA -PassThru
  Assert-Equal $reportA.Old.Mode 'Legacy' '回放报告包含旧算法结果'
  Assert-Equal $reportA.New.Mode 'New' '回放报告包含新算法结果'
  Assert-True ($reportA.New.FloorDwellSeconds -lt $reportA.Old.FloorDwellSeconds) '滞回场景下新算法减少到下限的无效停留'
  Assert-True ($reportA.New.OscillationCount -le $reportA.Old.OscillationCount) '滞回场景下新算法振荡次数不增加'
  Assert-True ($null -ne $reportA.New.TimeToCapSeconds -and ($null -eq $reportA.Old.TimeToCapSeconds -or $reportA.New.TimeToCapSeconds -le $reportA.Old.TimeToCapSeconds)) '滞回场景下新算法达标时间不劣于旧算法'
  Assert-True ($null -ne $reportA.New.TimeToTargetSeconds -and ($null -eq $reportA.Old.TimeToTargetSeconds -or $reportA.New.TimeToTargetSeconds -le $reportA.Old.TimeToTargetSeconds)) '滞回场景下新算法目标达标时间不劣于旧算法'

  $fixtureB = Join-Path $tempDir '高负载恢复场景.csv'
  $linesB = New-Object 'System.Collections.Generic.List[string]'
  $linesB.Add($linesA[0])
  $t0b = [DateTime]::UtcNow.Date.AddHours(2)
  for ($i = 0; $i -lt 90; $i++) {
    Add-ReplayRow -Lines $linesB -Time $t0b.AddSeconds($i * 5) -Discharge 22.0 -Charge 80 -Load 30 -Cap 18
  }
  $phase2Start = 90 * 5
  for ($i = 0; $i -lt 150; $i++) {
    Add-ReplayRow -Lines $linesB -Time $t0b.AddSeconds($phase2Start + $i * 5) -Discharge 12.0 -Charge 80 -Load 80 -Cap 18
  }
  [System.IO.File]::WriteAllLines($fixtureB, $linesB.ToArray(), (New-Object System.Text.UTF8Encoding($true)))
  $reportB = & $replayScript -Path $fixtureB -PassThru
  Assert-True ($null -ne $reportB.New.HighLoadRecoverySeconds) '恢复场景可计算新算法高负载恢复时间'
  Assert-True ($null -ne $reportB.Old.HighLoadRecoverySeconds) '恢复场景可计算旧算法高负载恢复时间'
  Assert-True ([double]$reportB.New.HighLoadRecoverySeconds -le ([double]$reportB.Old.HighLoadRecoverySeconds * 1.3 + 0.1)) '高负载恢复耗时不高于旧算法的 1.3 倍'
  Assert-True ([double]$reportB.New.TimeToFloorSeconds -lt [double]$reportB.Old.TimeToFloorSeconds) '严重超标时新算法更快降到安全下限'
  Assert-True ($null -ne $reportB.New.TimeToCapSeconds -and ($null -eq $reportB.Old.TimeToCapSeconds -or $reportB.New.TimeToCapSeconds -le $reportB.Old.TimeToCapSeconds)) '恢复场景下新算法达标时间不劣于旧算法'
  Assert-True ($null -ne $reportB.New.TimeToTargetSeconds -and ($null -eq $reportB.Old.TimeToTargetSeconds -or $reportB.New.TimeToTargetSeconds -le $reportB.Old.TimeToTargetSeconds)) '恢复场景下新算法目标达标时间不劣于旧算法'
  $textOutput = (& $replayScript -Path $fixtureA) -join "`n"
  Assert-True ($textOutput -match '旧算法' -and $textOutput -match '新算法' -and $textOutput -match '振荡=' -and $textOutput -match '下限停留=') '回放脚本可输出可读的新旧算法对比摘要'
}
finally {
  Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:testFailures.Count -gt 0) {
  throw ("控制算法测试失败：" + ($script:testFailures -join '；'))
}
Write-Output '控制算法测试全部通过：目标滞回、快速降载/缓慢恢复、稳定记忆、扰动等待、基础功耗标记、独显签名和回放对比正常。'