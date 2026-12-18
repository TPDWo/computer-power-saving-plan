# ReplayControlAlgorithm.ps1
# 使用采样记录 CSV 对比旧控制算法与第 9 项新算法的回放指标。
# 指标：达标时间、CPU 上限方向反转（振荡）次数、下限停留时间、高负载恢复耗时。

[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$Path,
  [switch]$PassThru
)

$ErrorActionPreference = 'Stop'
$projectDir = Split-Path -Parent $PSScriptRoot
$null = . (Join-Path $projectDir 'PowerSavingWorker.ps1')
$inv = [System.Globalization.CultureInfo]::InvariantCulture

# 回放专用：旧版控制器的目标计算，仅作为 Legacy 对比基线，不进入生产脚本。
function Get-LegacyReplayTarget {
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
  $floor = [math]::Min($script:ControlMinimumTargetWatts, $Cap)
  return [math]::Max($floor, [math]::Min($Cap, $target))
}

function ConvertTo-ReplayNumber {
  param([AllowNull()][object]$Value)
  if ($null -eq $Value) { return $null }
  $text = ([string]$Value).Trim()
  if ([string]::IsNullOrWhiteSpace($text)) { return $null }
  $number = 0.0
  if ([double]::TryParse($text, [System.Globalization.NumberStyles]::Float, $inv, [ref]$number)) {
    if ([double]::IsNaN($number) -or [double]::IsInfinity($number)) { return $null }
    return $number
  }
  return $null
}

function ConvertTo-ReplayInt {
  param([AllowNull()][object]$Value, [int]$Default = 0)
  if ($null -eq $Value) { return $Default }
  $number = 0
  if ([int]::TryParse(([string]$Value).Trim(), [ref]$number)) { return $number }
  return $Default
}

function Read-ReplaySamples {
  param([Parameter(Mandatory = $true)][string]$CsvPath)
  if (-not (Test-Path -LiteralPath $CsvPath)) { throw "采样记录不存在：$CsvPath" }
  $csvRows = @(Import-Csv -LiteralPath $CsvPath -Encoding UTF8)
  $result = New-Object 'System.Collections.Generic.List[object]'
  foreach ($row in $csvRows) {
    $time = ConvertTo-ControlUtcTime -Value (Get-SensorReadingPropertyValue -Object $row -Name 'TimestampUtc')
    if ($null -eq $time) { continue }
    $quality = [string](Get-SensorReadingPropertyValue -Object $row -Name 'DataQuality')
    if ([string]::IsNullOrWhiteSpace($quality)) { $quality = 'Normal' }
    $cap = ConvertTo-ReplayNumber -Value (Get-SensorReadingPropertyValue -Object $row -Name 'CapWatts')
    if ($null -eq $cap) { $cap = 18.0 }
    $recentRaw = Get-SensorReadingPropertyValue -Object $row -Name 'RecentSamples'
    $recentSamples = if ($null -eq $recentRaw -or [string]::IsNullOrWhiteSpace([string]$recentRaw)) { -1 } else { ConvertTo-ReplayInt -Value $recentRaw -Default -1 }
    $result.Add([pscustomobject]@{
      Time = $time
      DataQuality = $quality
      DischargeWatts = ConvertTo-ReplayNumber -Value (Get-SensorReadingPropertyValue -Object $row -Name 'DischargeWatts')
      ChargePercent = ConvertTo-ReplayNumber -Value (Get-SensorReadingPropertyValue -Object $row -Name 'ChargePercent')
      CpuLoad = ConvertTo-ReplayNumber -Value (Get-SensorReadingPropertyValue -Object $row -Name 'CpuLoad')
      CapWatts = [double]$cap
      RecentSamples = [int]$recentSamples
    })
  }
  if ($result.Count -eq 0) { throw "采样记录没有有效行：$CsvPath" }
  return @($result.ToArray())
}

function Get-ReplayAverage {
  param([System.Collections.Generic.List[double]]$Samples)
  if ($null -eq $Samples -or $Samples.Count -eq 0) { return $null }
  $sum = 0.0
  foreach ($value in $Samples) { $sum += [double]$value }
  return ($sum / $Samples.Count)
}

function Invoke-ReplaySimulation {
  param(
    [Parameter(Mandatory = $true)][object[]]$Samples,
    [Parameter(Mandatory = $true)][ValidateSet('Legacy', 'New')][string]$Mode
  )
  $recent = New-Object 'System.Collections.Generic.List[double]'
  $algorithmState = if ($Mode -eq 'New') { New-ControlAlgorithmState } else { $null }
  $currentMax = 60
  $startTime = [DateTime]$Samples[0].Time
  $lastAdjust = $startTime
  $timeline = New-Object 'System.Collections.Generic.List[object]'
  $windows = New-Object 'System.Collections.Generic.List[object]'
  $lastDirection = 0
  $oscillationCount = 0
  $adjustmentCount = 0
  $hasTarget = $false
  $timeToTargetSeconds = $null
  $timeToCapSeconds = $null
  $timeToFloorSeconds = $null
  $lastAverage = $null

  foreach ($sample in $Samples) {
    $quality = [string]$sample.DataQuality
    $cap = [double]$sample.CapWatts
    $charge = $sample.ChargePercent
    $load = $sample.CpuLoad
    $discharge = $sample.DischargeWatts
    $loadValue = if ($null -ne $load) { [double]$load } else { 0.0 }
    $chargeValue = if ($null -ne $charge) { [double]$charge } else { 0.0 }

    if ($Mode -eq 'New') {
      $target = [double](Update-ControlTargetState -State $algorithmState -ChargePercent $charge -CpuLoad $load -Cap $cap -AutoAdjust $true -DataQuality $quality)
    }
    else {
      $target = [double](Get-LegacyReplayTarget -ChargePercent $charge -CpuLoad $load -Cap $cap -AutoAdjust $true -DataQuality $quality)
    }

    if ($quality -eq 'Normal') {
      if ($null -ne $discharge -and [double]$discharge -gt 0) {
        $recent.Add([double]$discharge)
        if ($recent.Count -gt 6) { $recent.RemoveAt(0) }
      }
      else {
        $recent.Clear()
      }
    }
    elseif ($quality -eq 'Partial' -or $quality -eq 'Unavailable') {
      if ([int]$sample.RecentSamples -eq 0) { $recent.Clear() }
    }
    else {
      $recent.Clear()
    }

    $windowProcessed = $false
    if ($quality -eq 'Normal' -and $recent.Count -ge 6 -and (($sample.Time - $lastAdjust).TotalSeconds -ge 30)) {
      $average = Get-ReplayAverage -Samples $recent
      $lastAverage = $average
      $oldMax = $currentMax
      $action = 'Hold'
      if ($Mode -eq 'New') {
        $decision = Get-ControlAdjustmentDecision -State $algorithmState -AverageWatts ([double]$average) -LoadValue $load -TargetWatts $target -Cap $cap -CurrentMax $currentMax -AutoAdjust $true -DataQuality $quality -NowUtc $sample.Time
        $currentMax = [int]$decision.NewCpu
        $action = [string]$decision.Action
      }
      else {
        if (($average -gt ($target + 0.5) -or $average -gt $cap) -and $currentMax -gt 20) {
          $currentMax = [math]::Max(20, $currentMax - 5)
          $action = 'Reduce'
        }
        elseif ($average -lt ($target - 1.5) -and $loadValue -ge 55 -and $currentMax -lt 90) {
          $currentMax = [math]::Min(90, $currentMax + 3)
          $action = 'Recover'
        }
      }
      if (-not $hasTarget -and $average -le ($target + 0.5)) {
        $timeToTargetSeconds = ($sample.Time - $startTime).TotalSeconds
        $hasTarget = $true
      }
      if ($null -eq $timeToCapSeconds -and $average -le $cap) {
        $timeToCapSeconds = ($sample.Time - $startTime).TotalSeconds
      }
      if ($currentMax -ne $oldMax) {
        $direction = if ($currentMax -lt $oldMax) { -1 } else { 1 }
        if ($lastDirection -ne 0 -and $direction -ne $lastDirection) { $oscillationCount += 1 }
        $lastDirection = $direction
        $adjustmentCount += 1
      }
      $windows.Add([pscustomobject]@{
        Time = $sample.Time
        AverageWatts = [double]$average
        TargetWatts = [double]$target
        CapWatts = [double]$cap
        OldCpuMax = [int]$oldMax
        NewCpuMax = [int]$currentMax
        CpuLoad = [double]$loadValue
        Action = $action
      })
      $lastAdjust = $sample.Time
      $windowProcessed = $true
    }

    $timeline.Add([pscustomobject]@{
      Time = $sample.Time
      CurrentMax = [int]$currentMax
      CpuLoad = [double]$loadValue
      DataQuality = $quality
      AverageWatts = if ($windowProcessed) { $lastAverage } else { $null }
    })

    if ($null -eq $timeToFloorSeconds -and $currentMax -le 20) {
      $timeToFloorSeconds = ($sample.Time - $startTime).TotalSeconds
    }
  }

  $totalSeconds = 0.0
  $floorDwellSeconds = 0.0
  for ($index = 0; $index -lt $timeline.Count - 1; $index++) {
    $delta = ($timeline[$index + 1].Time - $timeline[$index].Time).TotalSeconds
    if ($delta -le 0) { continue }
    $totalSeconds += $delta
    if ([int]$timeline[$index].CurrentMax -le 20) { $floorDwellSeconds += $delta }
  }
  $floorPercent = if ($totalSeconds -gt 0) { 100.0 * $floorDwellSeconds / $totalSeconds } else { 0.0 }

  $highLoadRecoverySeconds = $null
  $recoveryStartIndex = -1
  for ($index = 0; $index -lt $timeline.Count; $index++) {
    if ([int]$timeline[$index].CurrentMax -le 20 -and $timeline[$index].DataQuality -eq 'Normal' -and [double]$timeline[$index].CpuLoad -ge 55) {
      $recoveryStartIndex = $index
      break
    }
  }
  if ($recoveryStartIndex -ge 0) {
    for ($index = $recoveryStartIndex + 1; $index -lt $timeline.Count; $index++) {
      if ($timeline[$index].DataQuality -eq 'Normal' -and [double]$timeline[$index].CpuLoad -ge 55 -and [int]$timeline[$index].CurrentMax -ge 60) {
        $highLoadRecoverySeconds = ($timeline[$index].Time - $timeline[$recoveryStartIndex].Time).TotalSeconds
        break
      }
    }
  }

  return [pscustomobject]@{
    Mode = $Mode
    TimeToCapSeconds = $timeToCapSeconds
    TimeToTargetSeconds = $timeToTargetSeconds
    TimeToFloorSeconds = $timeToFloorSeconds
    OscillationCount = [int]$oscillationCount
    FloorDwellSeconds = [double]$floorDwellSeconds
    FloorDwellPercent = [double]$floorPercent
    HighLoadRecoverySeconds = $highLoadRecoverySeconds
    AdjustmentCount = [int]$adjustmentCount
    FinalCpuMax = [int]$currentMax
  }
}

function Format-ReplayMetric {
  param([AllowNull()][object]$Value, [string]$Suffix = '')
  if ($null -eq $Value) { return 'N/A' }
  if ($Value -is [int] -or $Value -is [long]) { return ([string]$Value + $Suffix) }
  return (([double]$Value).ToString('0.0', $inv) + $Suffix)
}

$samples = Read-ReplaySamples -CsvPath $Path
$oldMetrics = Invoke-ReplaySimulation -Samples $samples -Mode 'Legacy'
$newMetrics = Invoke-ReplaySimulation -Samples $samples -Mode 'New'
$report = [pscustomobject]@{
  Source = $Path
  Old = $oldMetrics
  New = $newMetrics
}

if ($PassThru) {
  return $report
}

Write-Output ('控制算法回放对比：' + $Path)
Write-Output ('旧算法：达标(软上限)=' + (Format-ReplayMetric $oldMetrics.TimeToCapSeconds 's') + '，达标(目标)=' + (Format-ReplayMetric $oldMetrics.TimeToTargetSeconds 's') + '，首次到下限=' + (Format-ReplayMetric $oldMetrics.TimeToFloorSeconds 's') + '，振荡=' + $oldMetrics.OscillationCount + '次，下限停留=' + (Format-ReplayMetric $oldMetrics.FloorDwellSeconds 's') + '（' + (Format-ReplayMetric $oldMetrics.FloorDwellPercent '%') + '），高负载恢复=' + (Format-ReplayMetric $oldMetrics.HighLoadRecoverySeconds 's') + '，最终CPU=' + $oldMetrics.FinalCpuMax + '%')
Write-Output ('新算法：达标(软上限)=' + (Format-ReplayMetric $newMetrics.TimeToCapSeconds 's') + '，达标(目标)=' + (Format-ReplayMetric $newMetrics.TimeToTargetSeconds 's') + '，首次到下限=' + (Format-ReplayMetric $newMetrics.TimeToFloorSeconds 's') + '，振荡=' + $newMetrics.OscillationCount + '次，下限停留=' + (Format-ReplayMetric $newMetrics.FloorDwellSeconds 's') + '（' + (Format-ReplayMetric $newMetrics.FloorDwellPercent '%') + '），高负载恢复=' + (Format-ReplayMetric $newMetrics.HighLoadRecoverySeconds 's') + '，最终CPU=' + $newMetrics.FinalCpuMax + '%')