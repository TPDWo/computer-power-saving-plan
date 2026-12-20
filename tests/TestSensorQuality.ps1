# 测试传感器数据质量.ps1
# 模拟 CIM/性能计数器、无电池、插电、数据缺失、失败时序、多电池汇总、目标中性值和 CSV 记录。
# 使用临时目录，不触碰正式配置、正式状态和真实电源方案。

$ErrorActionPreference = 'Stop'
$projectDir = Split-Path -Parent $PSScriptRoot
$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ('BatterySaverSensorQualityTest_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
$env:POWER_SAVING_PLAN_DATA_ROOT = $tempDir
$null = . (Join-Path $projectDir 'PowerSavingWorker.ps1')

$LogDir = Join-Path $tempDir 'logs'
$LogPath = Join-Path $LogDir 'power-saving.log'
$OldLogPath = Join-Path $LogDir 'power-saving.old.log'
$StatusPath = Join-Path $LogDir 'current-status.txt'
$script:testFailures = New-Object 'System.Collections.Generic.List[string]'
$script:CimResponses = @{}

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

function Set-CimResponse {
  param([string]$ClassName, [object[]]$Items = @(), [bool]$Throw = $false, [string]$Message = '模拟查询失败')
  $script:CimResponses[$ClassName] = [pscustomobject]@{
    Items = @($Items)
    Throw = $Throw
    Message = $Message
  }
}

function Reset-SensorMocks {
  Reset-BatteryFullCapacityCache
  $script:CimResponses = @{}
  Set-CimResponse 'Win32_PerfFormattedData_PerfOS_Processor' @([pscustomobject]@{ Name = '_Total'; PercentProcessorTime = 10 })
  Set-CimResponse 'Win32_Processor' @([pscustomobject]@{ LoadPercentage = 10 })
  Set-CimResponse 'Win32_Battery' @()
  $script:CimResponses['BatteryStatus'] = [pscustomobject]@{ Items = @(); Throw = $false; Message = '' }
  $script:CimResponses['BatteryFullChargedCapacity'] = [pscustomobject]@{ Items = @(); Throw = $false; Message = '' }
}

function Add-BatteryStatusMock {
  param(
    [string]$InstanceName = 'ACPI\PNP0C0A\0_0',
    [double]$DischargeRate = 0,
    [double]$RemainingCapacity = 50000,
    [bool]$PowerOnline = $true,
    [bool]$Charging = $false,
    [bool]$Discharging = $false
  )
  $items = @($script:CimResponses['BatteryStatus'].Items)
  $items += [pscustomobject]@{
    InstanceName = $InstanceName
    DischargeRate = $DischargeRate
    RemainingCapacity = $RemainingCapacity
    PowerOnline = $PowerOnline
    Charging = $Charging
    Discharging = $Discharging
  }
  $script:CimResponses['BatteryStatus'] = [pscustomobject]@{ Items = $items; Throw = $false; Message = '' }
}

function Add-FullCapacityMock {
  param([string]$InstanceName = 'ACPI\PNP0C0A\0_0', [double]$FullChargedCapacity = 50000)
  $items = @($script:CimResponses['BatteryFullChargedCapacity'].Items)
  $items += [pscustomobject]@{ InstanceName = $InstanceName; FullChargedCapacity = $FullChargedCapacity }
  $script:CimResponses['BatteryFullChargedCapacity'] = [pscustomobject]@{ Items = $items; Throw = $false; Message = '' }
}

function Get-CimInstance {
  [CmdletBinding()]
  param([string]$Namespace = '', [string]$ClassName = '', [string]$Filter = '')
  $entry = $script:CimResponses[$ClassName]
  if ($null -eq $entry) { return @() }
  if ($entry.Throw) { throw $entry.Message }
  return $entry.Items
}

function New-FakeQualityReading {
  param([string]$Quality)
  return [pscustomobject]@{ DataQuality = $Quality }
}

function Get-TestLiveTarget {
  param(
    [AllowNull()][object]$ChargePercent,
    [AllowNull()][object]$CpuLoad,
    [double]$Cap = 18.0,
    [bool]$AutoAdjust = $true,
    [string]$DataQuality = 'Normal'
  )
  $state = New-ControlAlgorithmState
  return [double](Update-ControlTargetState -State $state -ChargePercent $ChargePercent -CpuLoad $CpuLoad -Cap $Cap -AutoAdjust $AutoAdjust -DataQuality $DataQuality)
}

function Get-TestReadingTarget {
  param(
    [Parameter(Mandatory = $true)][object]$Reading,
    [double]$Cap = 18.0,
    [bool]$AutoAdjust = $true
  )
  $quality = Get-SensorReadingDataQuality -Reading $Reading
  $charge = if (Test-SensorReadingKnown -Reading $Reading -Name 'ChargePercent') { Get-SensorReadingPropertyValue -Object $Reading -Name 'ChargePercent' } else { $null }
  $load = if (Test-SensorReadingKnown -Reading $Reading -Name 'CpuLoad') { Get-SensorReadingPropertyValue -Object $Reading -Name 'CpuLoad' } else { $null }
  $state = New-ControlAlgorithmState
  return [double](Update-ControlTargetState -State $state -ChargePercent $charge -CpuLoad $load -Cap $Cap -AutoAdjust $AutoAdjust -DataQuality $quality)
}

try {
  # 1. 质量文案、未知标记与旧版读数兼容
  Assert-Equal (Get-SensorQualityText 'Normal') '正常' '正常状态文案正确'
  Assert-Equal (Get-SensorQualityText 'PluggedNoDischarge') '插电无放电' '插电无放电文案正确'
  Assert-Equal (Get-SensorQualitySuffix 'Stale') '数据已过期，暂不调节' '过期后缀正确'
  $legacyReading = [pscustomobject]@{ DischargeWatts = 12.3; RemainingWh = 40.0; ChargePercent = 66; CpuLoad = 35 }
  Assert-Equal (Get-SensorReadingDataQuality $legacyReading) 'Normal' '缺少质量字段的旧读数按正常兼容'
  Assert-True (Test-SensorReadingKnown $legacyReading 'CpuLoad') '旧读数有值时视为已知'
  Assert-Equal (Get-TestLiveTarget -ChargePercent 66 -CpuLoad 35 -Cap 18 -AutoAdjust $true) 16.5 '正常目标计算基准保持不变'

  # 2. 多电池汇总、容量加权电量和性能计数器 CPU 负载
  Reset-SensorMocks
  Set-CimResponse 'Win32_PerfFormattedData_PerfOS_Processor' @([pscustomobject]@{ Name = '_Total'; PercentProcessorTime = 23.5 })
  Add-BatteryStatusMock -InstanceName 'BAT0' -DischargeRate 6500 -RemainingCapacity 30000 -PowerOnline $false -Discharging $true
  Add-BatteryStatusMock -InstanceName 'BAT1' -DischargeRate 3500 -RemainingCapacity 20000 -PowerOnline $false -Discharging $true
  Add-FullCapacityMock -InstanceName 'BAT0' -FullChargedCapacity 60000
  Add-FullCapacityMock -InstanceName 'BAT1' -FullChargedCapacity 20000
  Set-CimResponse 'Win32_Battery' @(
    [pscustomobject]@{ EstimatedChargeRemaining = 90 },
    [pscustomobject]@{ EstimatedChargeRemaining = 90 }
  )
  $multi = Get-BatteryReading
  Assert-Equal $multi.DataQuality 'Normal' '多电池放电时为正常状态'
  Assert-Equal $multi.BatteryCount 2 '多电池实例数正确'
  Assert-Equal $multi.DischargeWatts 10 '多电池放电功率汇总正确'
  Assert-Equal $multi.RemainingWh 50 '多电池剩余容量汇总正确'
  Assert-Equal $multi.ChargePercent 62.5 '多电池电量按容量加权为62.5%'
  Assert-True ($multi.DischargeKnown -and $multi.RemainingKnown -and $multi.ChargeKnown) '多电池各数值标记为已知'
  Assert-Equal $multi.CpuLoad 23.5 '优先使用性能计数器 CPU 负载'
  Assert-Equal $multi.PowerOnline $false '多电池供电状态取自 BatteryStatus'
  Assert-True (-not $multi.MissingFields.Contains('CpuLoad')) 'CPU 负载已知时不在缺失字段'

  # 3. CPU 负载回退与完全失败不能当成 0%
  Reset-SensorMocks
  Add-BatteryStatusMock -DischargeRate 8000 -RemainingCapacity 40000 -PowerOnline $false -Discharging $true
  Add-FullCapacityMock
  Set-CimResponse 'Win32_PerfFormattedData_PerfOS_Processor' @() -Throw $true -Message '性能计数器不可用'
  Set-CimResponse 'Win32_Processor' @(
    [pscustomobject]@{ LoadPercentage = 40 },
    [pscustomobject]@{ LoadPercentage = 60 }
  )
  $fallbackCpu = Get-BatteryReading
  Assert-Equal $fallbackCpu.CpuLoad 50 '性能计数器失败时回退 Win32_Processor 平均值'
  Assert-True $fallbackCpu.CpuLoadKnown '回退负载标记为已知'
  Assert-Equal $fallbackCpu.DataQuality 'Normal' 'CPU 回退成功后仍为正常状态'

  Set-CimResponse 'Win32_PerfFormattedData_PerfOS_Processor' @() -Throw $true -Message '性能计数器不可用'
  Set-CimResponse 'Win32_Processor' @() -Throw $true -Message '处理器查询失败'
  $noCpu = Get-BatteryReading
  Assert-True (-not $noCpu.CpuLoadKnown) 'CPU 两个来源都失败时标记未知'
  Assert-True ($null -eq $noCpu.CpuLoad) 'CPU 读取失败保持 null 而不是 0%'
  Assert-Equal $noCpu.DataQuality 'Partial' 'CPU 负载未知时状态为部分缺失'
  Assert-True ($noCpu.MissingFields.Contains('CpuLoad')) '缺失字段包含 CPU 负载'
  Assert-Equal (Get-TestReadingTarget -Reading $noCpu -Cap 18 -AutoAdjust $true) 15.5 'CPU 未知时目标为中性15.5W而不是误判轻载'

  # 4. 无电池状态
  Reset-SensorMocks
  $noBattery = Get-BatteryReading
  Assert-Equal $noBattery.DataQuality 'NoBattery' '空电池列表且查询成功识别为无电池'
  Assert-True (-not $noBattery.ChargeKnown -and $null -eq $noBattery.ChargePercent) '无电池时电量保持未知而不是100%'
  Assert-True (-not $noBattery.DischargeKnown -and $null -eq $noBattery.DischargeWatts) '无电池时放电功率保持未知而不是0W'
  Assert-True $noBattery.CpuLoadKnown '无电池时仍可读取CPU负载'
  Assert-Equal (Get-TestReadingTarget -Reading $noBattery -Cap 18 -AutoAdjust $true) 15.5 '无电池时采用中性目标'
  $noBatteryState = [pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 60; DataQuality = $noBattery.DataQuality; DataQualitySuffix = $noBattery.DataQualitySuffix }
  Assert-Equal (Get-RuntimeStatusText -State $noBatteryState) '当前目标 15.5 W · CPU 上限 60% · 无电池，暂不调节' '无电池时托盘追加异常后缀'

  Assert-Equal (Get-TestLiveTarget -ChargePercent 50 -CpuLoad 10 -Cap 18 -AutoAdjust $true) 14.5 'CPU轻载正常数据仍按既有低负载分支计算目标'
  $cpuLightReading = New-SensorReading -DischargeWatts 12 -RemainingWh 40 -ChargePercent 50 -CpuLoad 10 -DischargeKnown $true -RemainingKnown $true -ChargeKnown $true -CpuLoadKnown $true -DataQuality 'Normal'
  Assert-Equal (Get-TestReadingTarget -Reading $cpuLightReading -Cap 18 -AutoAdjust $true) 14.5 'CPU轻载正常读数目标计算正确'

  # 5. 插电无放电状态
  Reset-SensorMocks
  Add-BatteryStatusMock -DischargeRate 0 -RemainingCapacity 50000 -PowerOnline $true -Charging $false -Discharging $false
  Add-FullCapacityMock -FullChargedCapacity 50000
  $plugged = Get-BatteryReading
  Assert-Equal $plugged.DataQuality 'PluggedNoDischarge' '插电且放电为0识别为插电无放电'
  Assert-Equal $plugged.ChargePercent 100 '插电时按满电容量计算100%电量'
  Assert-Equal $plugged.DischargeWatts 0 '插电无放电时放电功率为0W'
  Assert-True $plugged.PowerOnline '插电状态为只读 True'
  Assert-Equal (Get-TestReadingTarget -Reading $plugged -Cap 18 -AutoAdjust $true) 15.5 '插电无放电采用中性目标'
  Assert-Equal (Get-SensorQualitySuffix $plugged.DataQuality) '插电中，无放电数据' '插电无放电后缀正确'

  # 6. 传感器完全失败：不能默认100%或0%
  Reset-SensorMocks
  Set-CimResponse 'BatteryStatus' @() -Throw $true -Message 'BatteryStatus 查询失败'
  Set-CimResponse 'Win32_Battery' @() -Throw $true -Message 'Win32_Battery 查询失败'
  $unavailable = Get-BatteryReading
  Assert-Equal $unavailable.DataQuality 'Unavailable' '电池接口失败识别为传感器不可用'
  Assert-True ($null -eq $unavailable.ChargePercent -and -not $unavailable.ChargeKnown) '失败时电量保持未知而不是100%'
  Assert-True ($null -eq $unavailable.DischargeWatts -and -not $unavailable.DischargeKnown) '失败时放电功率保持未知而不是0W'
  Assert-True ($unavailable.MissingFields -contains 'ChargePercent' -and $unavailable.MissingFields -contains 'DischargeWatts') '失败时缺失字段完整记录'
  Assert-Equal (Get-NeutralTargetWatts -Cap 18) 15.5 '中性目标在18W软上限下为15.5W'
  Assert-Equal (Get-NeutralTargetWatts -Cap 10) 10 '中性目标在低软上限10W下不超过软上限'
  Assert-Equal (Get-NeutralTargetWatts -Cap 13) 13 '中性目标在13W软上限下为13W'
  Assert-Equal (Get-TestLiveTarget -ChargePercent $null -CpuLoad $null -Cap 18 -AutoAdjust $false -DataQuality 'Unavailable') 18 '自动调节关闭时异常仍返回软上限'

  # 7. 电量读取失败不能默认100%
  Reset-SensorMocks
  Add-BatteryStatusMock -DischargeRate 7000 -RemainingCapacity 40000 -PowerOnline $false -Discharging $true
  $script:CimResponses['BatteryFullChargedCapacity'] = [pscustomobject]@{ Items = @(); Throw = $true; Message = '满容量查询失败' }
  Set-CimResponse 'Win32_Battery' @([pscustomobject]@{ EstimatedChargeRemaining = $null })
  $noCharge = Get-BatteryReading
  Assert-Equal $noCharge.DataQuality 'Partial' '电量未知时状态为部分缺失'
  Assert-True (-not $noCharge.ChargeKnown -and $null -eq $noCharge.ChargePercent) '电量读取失败保持未知而不是100%'
  Assert-True ($noCharge.MissingFields.Contains('ChargePercent')) '电量未知记录在缺失字段'
  Assert-True $noCharge.DischargeKnown '电量未知不影响已读取的放电功率标记'
  Assert-Equal (Get-TestReadingTarget -Reading $noCharge -Cap 18 -AutoAdjust $true) 15.5 '电量未知时目标为中性而不进入高电量分支'

  # 8. 状态机：单次异常跳过、连续2次清空、20秒过期、恢复重置
  $sensorState = New-SensorQualityState
  $t0 = [DateTime]::UtcNow
  $r1 = Get-ManagedBatteryReading -SensorState $sensorState -Reading (New-FakeQualityReading 'Normal') -NowUtc $t0
  Assert-Equal $r1.DataQuality 'Normal' '首个正常样本保持正常'
  Assert-True (-not $r1.ClearRecent) '正常样本不清空历史'

  $r2 = Get-ManagedBatteryReading -SensorState $sensorState -Reading (New-FakeQualityReading 'Partial') -NowUtc $t0.AddSeconds(5)
  Assert-Equal $r2.DataQuality 'Partial' '单次部分缺失保持部分缺失状态'
  Assert-Equal $r2.ConsecutiveAbnormal 1 '单次异常计数为1'
  Assert-True (-not $r2.ClearRecent) '单次异常跳过但不清空历史样本'

  $r3 = Get-ManagedBatteryReading -SensorState $sensorState -Reading (New-FakeQualityReading 'Normal') -NowUtc $t0.AddSeconds(10)
  Assert-Equal $r3.ConsecutiveAbnormal 0 '恢复正常后连续异常计数清零'
  Assert-True (-not $r3.ClearRecent) '恢复正常后不要求清空历史'

  $r4 = Get-ManagedBatteryReading -SensorState $sensorState -Reading (New-FakeQualityReading 'Unavailable') -NowUtc $t0.AddSeconds(15)
  Assert-Equal $r4.ConsecutiveAbnormal 1 '新的单次不可用计数为1'
  Assert-True (-not $r4.ClearRecent) '新的单次不可用不清空历史'

  $r5 = Get-ManagedBatteryReading -SensorState $sensorState -Reading (New-FakeQualityReading 'Unavailable') -NowUtc $t0.AddSeconds(20)
  Assert-Equal $r5.ConsecutiveAbnormal 2 '连续2次异常计数为2'
  Assert-True $r5.ClearRecent '连续2次异常应清空历史样本'

  $r6 = Get-ManagedBatteryReading -SensorState $sensorState -Reading (New-FakeQualityReading 'Partial') -NowUtc $t0.AddSeconds(35)
  Assert-Equal $r6.DataQuality 'Stale' '距最后完整读数超过20秒标记为数据过期'
  Assert-True $r6.ClearRecent '数据过期时清空历史样本'
  Assert-Equal $r6.DataQualitySuffix '数据已过期，暂不调节' '数据过期后缀正确'

  $r7 = Get-ManagedBatteryReading -SensorState $sensorState -Reading (New-FakeQualityReading 'Normal') -NowUtc $t0.AddSeconds(40)
  Assert-Equal $r7.DataQuality 'Normal' '过期后收到完整正常样本恢复为正常'
  Assert-Equal $r7.ConsecutiveAbnormal 0 '过期恢复后异常计数清零'
  Assert-True (-not $r7.ClearRecent) '过期恢复后不要求继续清空'

  # 9. 未知读数与真实高电量读数必须进入不同控制状态，不能因目标值同为 15.5W 而混用状态
  $unknownReading = New-SensorReading -DataQuality 'Partial'
  $unknownState = New-ControlAlgorithmState
  $unknownValue = [double](Update-ControlTargetState -State $unknownState -ChargePercent $null -CpuLoad $null -Cap 18 -AutoAdjust $true -DataQuality 'Partial')
  $knownHighCharge = New-SensorReading -ChargePercent 100 -CpuLoad 20 -ChargeKnown $true -CpuLoadKnown $true -DischargeWatts 10 -DischargeKnown $true -RemainingWh 50 -RemainingKnown $true -DataQuality 'Normal'
  $knownState = New-ControlAlgorithmState
  $knownValue = [double](Update-ControlTargetState -State $knownState -ChargePercent 100 -CpuLoad 20 -Cap 18 -AutoAdjust $true -DataQuality 'Normal')
  Assert-True ($unknownValue -eq 15.5 -and $knownValue -eq 15.5) '未知目标与已知高电量轻载目标数值可为相同15.5W'
  Assert-True ($unknownState.ChargeBand -eq '' -and $unknownState.LoadBand -eq '') '未知读数保持空档位，不污染滞回状态'
  Assert-True ($knownState.ChargeBand -eq 'High' -and $knownState.LoadBand -eq 'Low') '已知高电量轻载读数正确进入 High/Low 档位'

  # 10. 状态文本清晰显示未知值、质量原因和只读供电状态
  Write-IdleStatus -Reason '传感器测试前清理'
  $wrote = Write-RunningStatus -Reading $plugged -AverageWatts 0 -TargetWatts 15.5 -Cap 18 -AutoAdjust $true -CurrentMax 60 -RecentSamples 0
  Assert-True $wrote '插电无放电状态文本应成功写入'
  $pluggedStatusText = Get-Content -LiteralPath $StatusPath -Raw -Encoding UTF8
  Assert-True ($pluggedStatusText -match '数据质量：插电无放电') '插电状态文本包含插电无放电原因'
  Assert-True ($pluggedStatusText -match '供电状态：插电（仅显示）') '插电状态文本只读显示插电状态'
  Assert-True ($pluggedStatusText -match '当前放电功率：0 W') '插电状态文本正确显示0W放电功率'
  Assert-True ($pluggedStatusText -match '30秒平均功率：暂无') '插电无样本时平均功率显示暂无'

  Reset-SensorMocks
  $statusUnavailable = New-SensorReading -CpuLoad $null -CpuLoadKnown $false -MissingFields @('DischargeWatts', 'RemainingWh', 'ChargePercent', 'CpuLoad') -DataQuality 'Unavailable' -DataQualityDetail '模拟失败'
  Write-IdleStatus -Reason '传感器测试前清理'
  $wrote = Write-RunningStatus -Reading $statusUnavailable -AverageWatts 0 -TargetWatts 15.5 -Cap 18 -AutoAdjust $true -CurrentMax 60 -RecentSamples 0
  Assert-True $wrote '异常读数状态文本应成功写入'
  $statusText = Get-Content -LiteralPath $StatusPath -Raw -Encoding UTF8
  Assert-True ($statusText -match '数据质量：传感器不可用') '状态文本包含数据质量原因'
  Assert-True ($statusText -match '供电状态：未知（仅显示）') '状态文本仅只读显示供电状态'
  Assert-True ($statusText -match '当前放电功率：未知') '未知放电功率显示未知而不是0W'
  Assert-True ($statusText -match 'CPU负载：未知') '未知CPU负载显示未知而不是0%'
  Assert-True ($statusText -match '剩余电量：未知') '未知电量显示未知而不是100%'
  Assert-True ($statusText -match '30秒平均功率：暂无') '无样本时平均功率显示暂无而不是0.0W'
  Assert-True ($statusText -notmatch 'CPU负载：0%' -and $statusText -notmatch '剩余电量：100%') '状态文本不包含伪造的0%或100%'

  $normalConfig = [pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 60; DataQuality = 'Normal'; DataQualitySuffix = '' }
  Assert-Equal (Get-RuntimeStatusText -State $normalConfig) '当前目标 15.5 W · CPU 上限 60%' '正常时托盘文案保持不变'
  $partialState = [pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 60; DataQuality = 'Partial'; DataQualitySuffix = '数据不完整，暂不调节' }
  Assert-Equal (Get-RuntimeStatusText -State $partialState) '当前目标 15.5 W · CPU 上限 60% · 数据不完整，暂不调节' '部分缺失时托盘追加后缀'
  $oldState = [pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 60 }
  Assert-Equal (Get-RuntimeStatusText -State $oldState) '当前目标 15.5 W · CPU 上限 60%' '旧状态缺少质量字段时按正常兼容'

  # 11. 采样 CSV：表头一次、未知值留空、轮转与写入失败不抛异常
  $csvDir = Join-Path $tempDir 'CSV'
  $csvPath = Join-Path $csvDir 'sensor-samples.csv'
  $oldCsvPath = Join-Path $csvDir 'sensor-samples.old.csv'
  Write-SensorSampleCsv -LogDir $csvDir -Reading $unknownReading -AverageWatts $null -RecentSamples 0 -TargetWatts 15.5 -CapWatts 18 -CurrentMax 60 | Out-Null
  $normalReading = New-SensorReading -DischargeWatts 12.3 -RemainingWh 40 -ChargePercent 66 -CpuLoad 35 -DischargeKnown $true -RemainingKnown $true -ChargeKnown $true -CpuLoadKnown $true -PowerOnlineKnown $true -PowerOnline $false -BatteryCount 1 -DataQuality 'Normal'
  Write-SensorSampleCsv -LogDir $csvDir -Reading $normalReading -AverageWatts 12.3 -RecentSamples 6 -TargetWatts 15.5 -CapWatts 18 -CurrentMax 60 | Out-Null
  $lines = @(Get-Content -LiteralPath $csvPath -Encoding UTF8)
  Assert-Equal $lines.Count 3 'CSV 应包含一行表头和两行样本'
  Assert-Equal ($lines[0] -split ',')[0] 'TimestampUtc' 'CSV 表头第一列正确'
  Assert-True ($lines[1] -match 'Partial,传感器数据不完整') 'CSV 记录异常质量状态'
  Assert-True ($lines[1] -match ',,,') 'CSV 未知数值字段留空'
  Assert-True ($lines[2] -match ',Normal,正常,False,True,1,12.3,40,66,35,12.3,6,15.5,18,60,') 'CSV 正常行各字段正确'

  [System.IO.File]::WriteAllBytes($csvPath, (New-Object byte[] (2MB + 16)))
  Write-SensorSampleCsv -LogDir $csvDir -Reading $normalReading -AverageWatts 12.3 -RecentSamples 6 -TargetWatts 15.5 -CapWatts 18 -CurrentMax 60 | Out-Null
  Assert-True (Test-Path -LiteralPath $oldCsvPath) 'CSV 超过2MB后应轮转为旧文件'
  $rotatedNew = @(Get-Content -LiteralPath $csvPath -Encoding UTF8)
  Assert-Equal $rotatedNew.Count 2 '轮转后新文件包含表头和一行样本'
  Assert-True ($rotatedNew[0] -match '^TimestampUtc,') '轮转后新文件重新写入表头'

  $blockedDir = Join-Path $tempDir 'CSV被文件占用'
  Set-Content -LiteralPath $blockedDir -Value 'blocked' -Encoding UTF8
  $csvThrew = $false
  $csvOk = $true
  try { $csvOk = Write-SensorSampleCsv -LogDir $blockedDir -Reading $normalReading -AverageWatts 12.3 -RecentSamples 6 -TargetWatts 15.5 -CapWatts 18 -CurrentMax 60 }
  catch { $csvThrew = $true }
  Assert-True (-not $csvThrew) 'CSV 日志目录不可用时写入不抛异常'
  Assert-True (-not $csvOk) 'CSV 日志目录不可用时返回失败供调用方记录一次提示'
}
finally {
  Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:testFailures.Count -gt 0) {
  throw ("传感器数据质量测试失败：" + ($script:testFailures -join '；'))
}
Write-Output '传感器数据质量测试全部通过：多电池汇总、CPU回退与未知保护、六类质量状态、异常时序、中性目标、状态文案和采样CSV正常。'