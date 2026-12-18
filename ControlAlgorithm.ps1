# ControlAlgorithm.ps1
# 第 9 项：目标滞回、快速降载/缓慢恢复、稳定 CPU 上限记忆、扰动等待和基础功耗超限判断。
# 约束：所选瓦数是控制目标/软上限，不是硬件功耗墙。

$script:ControlMinCpu = 20
$script:ControlMaxCpu = 90
$script:ControlInitialCpu = 60
$script:ControlStableCycles = 2
$script:ControlRecoverConfirmCycles = 2
$script:ControlStabilizeSeconds = 60
$script:ControlMemoryVersion = 1
$script:ControlMemoryMaxAgeHours = 24.0
$script:ControlMemoryTargetToleranceWatts = 1.0
$script:ControlBasePowerToleranceWatts = 0.2
$script:ControlBasePowerClearToleranceWatts = 0.3
$script:ControlFloorWarnCycles = 3
$script:ControlMinimumTargetWatts = 12.0

function ConvertTo-ControlFiniteDouble {
  param([AllowNull()][object]$Value)
  if ($null -eq $Value) { return $null }
  try {
    $number = [double]$Value
    if ([double]::IsNaN($number) -or [double]::IsInfinity($number)) { return $null }
    return $number
  }
  catch {
    return $null
  }
}

function ConvertTo-ControlUtcTime {
  param([AllowNull()][object]$Value)
  if ($null -eq $Value) { return $null }
  if ($Value -is [DateTime]) {
    return ([DateTime]$Value).ToUniversalTime()
  }
  $text = [string]$Value
  if ([string]::IsNullOrWhiteSpace($text)) { return $null }
  $parsed = [DateTime]::MinValue
  if ([DateTime]::TryParse($text, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) {
    return $parsed.ToUniversalTime()
  }
  if ([DateTime]::TryParse($text, [System.Globalization.CultureInfo]::CurrentCulture, [System.Globalization.DateTimeStyles]::AssumeLocal, [ref]$parsed)) {
    return $parsed.ToUniversalTime()
  }
  return $null
}

function New-ControlAlgorithmState {
  return [pscustomobject]@{
    Version = 2
    ChargeBand = ''
    LoadBand = ''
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
    LastTargetWatts = 0.0
    StartupCapReused = $false
  }
}

function Reset-ControlAlgorithmEpisodes {
  param([Parameter(Mandatory = $true)][object]$State)
  $State.RecoveryStreak = 0
  $State.StableStreak = 0
  $State.FloorOverStreak = 0
  $State.FloorClearStreak = 0
  $State.BasePowerExceedsLimit = $false
  $State.BasePowerExceededAtUtc = ''
  $State.BasePowerAverageWatts = $null
}

function Reset-ControlDisturbance {
  param(
    [Parameter(Mandatory = $true)][object]$State,
    [string]$Reason = '',
    [DateTime]$NowUtc = [DateTime]::UtcNow,
    [double]$WaitSeconds = $script:ControlStabilizeSeconds
  )
  $now = ConvertTo-ControlUtcTime -Value $NowUtc
  if ($null -eq $now) { $now = [DateTime]::UtcNow }
  $State.ChargeBand = ''
  $State.LoadBand = ''
  Reset-ControlAlgorithmEpisodes -State $State
  $State.StabilizeUntilUtc = $now.AddSeconds($WaitSeconds).ToString('o')
  $State.DisturbanceReason = [string]$Reason
  $State.LastAction = 'Stabilize'
  $State.LastActionReason = [string]$Reason
  $State.LastCpuBefore = 0
  $State.LastCpuAfter = 0
}

function Test-ControlStabilizing {
  param(
    [AllowNull()][object]$State,
    [DateTime]$NowUtc = [DateTime]::UtcNow
  )
  if ($null -eq $State) { return $false }
  $until = ConvertTo-ControlUtcTime -Value (Get-SensorReadingPropertyValue -Object $State -Name 'StabilizeUntilUtc')
  if ($null -eq $until) { return $false }
  $now = ConvertTo-ControlUtcTime -Value $NowUtc
  if ($null -eq $now) { return $false }
  return ($now -lt $until)
}

function Update-ControlTargetState {
  param(
    [Parameter(Mandatory = $true)][object]$State,
    [AllowNull()][object]$ChargePercent,
    [AllowNull()][object]$CpuLoad,
    [double]$Cap = 18.0,
    [bool]$AutoAdjust = $true,
    [string]$DataQuality = 'Normal'
  )
  if ([string]::IsNullOrWhiteSpace($DataQuality)) { $DataQuality = 'Normal' }
  if (-not $AutoAdjust) {
    $State.ChargeBand = ''
    $State.LoadBand = ''
    $State.LastTargetWatts = [double]$Cap
    return [double]$Cap
  }
  if ($DataQuality -ne 'Normal') {
    $State.ChargeBand = ''
    $State.LoadBand = ''
    $target = Get-NeutralTargetWatts -Cap $Cap
    $State.LastTargetWatts = [double]$target
    return [double]$target
  }

  $charge = ConvertTo-ControlFiniteDouble -Value $ChargePercent
  $load = ConvertTo-ControlFiniteDouble -Value $CpuLoad
  if ($null -eq $charge -or $null -eq $load) {
    $State.ChargeBand = ''
    $State.LoadBand = ''
    $target = Get-NeutralTargetWatts -Cap $Cap
    $State.LastTargetWatts = [double]$target
    return [double]$target
  }

  $chargeBand = [string]$State.ChargeBand
  $loadBand = [string]$State.LoadBand

  if (@('VeryLow', 'Low', 'Mid', 'High') -notcontains $chargeBand) {
    if ($charge -lt 15) { $chargeBand = 'VeryLow' }
    elseif ($charge -lt 30) { $chargeBand = 'Low' }
    elseif ($charge -lt 60) { $chargeBand = 'Mid' }
    else { $chargeBand = 'High' }
  }
  else {
    switch ($chargeBand) {
      'High' {
        if ($charge -lt 15) { $chargeBand = 'VeryLow' }
        elseif ($charge -lt 30) { $chargeBand = 'Low' }
        elseif ($charge -lt 60) { $chargeBand = 'Mid' }
      }
      'Mid' {
        if ($charge -lt 15) { $chargeBand = 'VeryLow' }
        elseif ($charge -lt 30) { $chargeBand = 'Low' }
        elseif ($charge -ge 62) { $chargeBand = 'High' }
      }
      'Low' {
        if ($charge -lt 15) { $chargeBand = 'VeryLow' }
        elseif ($charge -ge 60) { $chargeBand = 'High' }
        elseif ($charge -ge 32) { $chargeBand = 'Mid' }
      }
      'VeryLow' {
        if ($charge -ge 60) { $chargeBand = 'High' }
        elseif ($charge -ge 30) { $chargeBand = 'Mid' }
        elseif ($charge -ge 17) { $chargeBand = 'Low' }
      }
    }
  }

  if (@('Low', 'Normal', 'High') -notcontains $loadBand) {
    if ($load -ge 70) { $loadBand = 'High' }
    elseif ($load -le 20) { $loadBand = 'Low' }
    else { $loadBand = 'Normal' }
  }
  else {
    switch ($loadBand) {
      'High' {
        if ($load -lt 65) {
          if ($load -le 20) { $loadBand = 'Low' } else { $loadBand = 'Normal' }
        }
      }
      'Low' {
        if ($load -gt 25) {
          if ($load -ge 70) { $loadBand = 'High' } else { $loadBand = 'Normal' }
        }
      }
      'Normal' {
        if ($load -ge 70) { $loadBand = 'High' }
        elseif ($load -le 20) { $loadBand = 'Low' }
      }
    }
  }

  [double]$target = 16.5
  switch ($chargeBand) {
    'VeryLow' {
      $target = 12.0
      if ($loadBand -eq 'High') { $target = 13.0 }
    }
    'Low' {
      $target = 14.0
      if ($loadBand -eq 'High') { $target = 15.0 }
      elseif ($loadBand -eq 'Low') { $target = 13.0 }
    }
    'Mid' {
      $target = 15.5
      if ($loadBand -eq 'High') { $target = $Cap }
      elseif ($loadBand -eq 'Low') { $target = 14.5 }
    }
    default {
      $target = 16.5
      if ($loadBand -eq 'High') { $target = $Cap }
      elseif ($loadBand -eq 'Low') { $target = 15.5 }
    }
  }
  $floor = [math]::Min($script:ControlMinimumTargetWatts, $Cap)
  $target = [math]::Max($floor, [math]::Min($Cap, $target))

  $State.ChargeBand = $chargeBand
  $State.LoadBand = $loadBand
  $State.LastTargetWatts = [double]$target
  return [double]$target
}

function Get-ControlAdjustmentDecision {
  param(
    [Parameter(Mandatory = $true)][object]$State,
    [double]$AverageWatts,
    [AllowNull()][object]$LoadValue = 0.0,
    [double]$TargetWatts,
    [double]$Cap,
    [int]$CurrentMax,
    [bool]$AutoAdjust = $true,
    [string]$DataQuality = 'Normal',
    [DateTime]$NowUtc = [DateTime]::UtcNow,
    [int]$MinCpu = $script:ControlMinCpu,
    [int]$MaxCpu = $script:ControlMaxCpu
  )
  if ([string]::IsNullOrWhiteSpace($DataQuality)) { $DataQuality = 'Normal' }
  $now = ConvertTo-ControlUtcTime -Value $NowUtc
  if ($null -eq $now) { $now = [DateTime]::UtcNow }
  $newMax = [int]$CurrentMax
  $action = 'Hold'
  $reason = ''
  $notifyBasePower = $false
  $basePowerCleared = $false
  $newlyStable = $false

  if (-not $AutoAdjust) {
    Reset-ControlAlgorithmEpisodes -State $State
    $action = 'Hold'
    $reason = '自动调节已关闭'
  }
  elseif ($DataQuality -ne 'Normal') {
    Reset-ControlAlgorithmEpisodes -State $State
    $action = 'Hold'
    $reason = '数据质量非正常，保持 CPU 上限'
  }
  else {
    $until = ConvertTo-ControlUtcTime -Value (Get-SensorReadingPropertyValue -Object $State -Name 'StabilizeUntilUtc')
    if ($null -ne $until -and $now -lt $until) {
      $State.RecoveryStreak = 0
      $State.StableStreak = 0
      $State.FloorOverStreak = 0
      $State.FloorClearStreak = 0
      $action = 'Stabilize'
      $reason = '扰动后稳定等待中'
    }
    else {
      if ($null -ne $until) {
        $State.StabilizeUntilUtc = ''
        $State.DisturbanceReason = ''
      }
      $load = ConvertTo-ControlFiniteDouble -Value $LoadValue
      if ($null -eq $load) { $load = 0.0 }

      $atFloor = ($CurrentMax -le $MinCpu)
      $severeOvershoot = ($AverageWatts -gt ($TargetWatts + 2.0)) -or ($AverageWatts -gt ($Cap + 0.5))
      $moderateOvershoot = ($AverageWatts -gt ($TargetWatts + 0.8)) -or ($AverageWatts -gt $Cap)
      $nearOvershoot = ($AverageWatts -gt ($TargetWatts + 0.3))

      if (-not $atFloor -and $severeOvershoot) {
        $newMax = [math]::Max($MinCpu, $CurrentMax - 10)
        $action = 'SevereReduce'
        $reason = '大幅超标，下降 10 个百分点'
      }
      elseif (-not $atFloor -and $moderateOvershoot) {
        $newMax = [math]::Max($MinCpu, $CurrentMax - 5)
        $action = 'Reduce'
        $reason = '超标，下降 5 个百分点'
      }
      elseif (-not $atFloor -and $nearOvershoot) {
        $newMax = [math]::Max($MinCpu, $CurrentMax - 3)
        $action = 'NearReduce'
        $reason = '接近目标但超标，下降 3 个百分点'
      }
      elseif ($atFloor -and ($AverageWatts -gt ($Cap + $script:ControlBasePowerToleranceWatts))) {
        $State.RecoveryStreak = 0
        $State.FloorClearStreak = 0
        $State.FloorOverStreak = [int]$State.FloorOverStreak + 1
        if ([int]$State.FloorOverStreak -ge $script:ControlFloorWarnCycles) {
          if (-not [bool]$State.BasePowerExceedsLimit) {
            $State.BasePowerExceedsLimit = $true
            $State.BasePowerExceededAtUtc = $now.ToString('o')
            $State.BasePowerAverageWatts = [double]$AverageWatts
            $notifyBasePower = $true
          }
          $action = 'FloorUnreachable'
          $reason = 'CPU 已在安全下限，平均放电仍超过软上限'
        }
        else {
          $action = 'FloorOver'
          $reason = 'CPU 已在安全下限，继续确认是否属于基础功耗超限'
        }
      }
      else {
        $State.FloorOverStreak = 0
        if ($atFloor -and ($AverageWatts -le ($Cap - $script:ControlBasePowerClearToleranceWatts))) {
          $State.FloorClearStreak = [int]$State.FloorClearStreak + 1
        }
        else {
          $State.FloorClearStreak = 0
        }
        if ($atFloor -and [bool]$State.BasePowerExceedsLimit -and [int]$State.FloorClearStreak -ge 2) {
          $State.BasePowerExceedsLimit = $false
          $State.BasePowerExceededAtUtc = ''
          $State.BasePowerAverageWatts = $null
          $basePowerCleared = $true
        }

        if ($atFloor -and ($AverageWatts -lt ($TargetWatts - 1.5)) -and $load -ge 55 -and $CurrentMax -lt $MaxCpu) {
          $State.RecoveryStreak = [int]$State.RecoveryStreak + 1
          if ([int]$State.RecoveryStreak -ge $script:ControlRecoverConfirmCycles) {
            $newMax = [math]::Min($MaxCpu, $CurrentMax + 5)
            $action = 'Recover'
            $reason = '连续 2 个周期低功耗且负载充足，上升 5 个百分点'
            $State.RecoveryStreak = 0
            if ([bool]$State.BasePowerExceedsLimit) {
              $State.BasePowerExceedsLimit = $false
              $State.BasePowerExceededAtUtc = ''
              $State.BasePowerAverageWatts = $null
              $basePowerCleared = $true
            }
          }
          else {
            $action = 'RecoveryPending'
            $reason = '满足恢复条件，等待连续第 2 个周期确认'
          }
        }
        elseif (-not $atFloor -and ($AverageWatts -lt ($TargetWatts - 1.5)) -and $load -ge 55 -and $CurrentMax -lt $MaxCpu) {
          $State.RecoveryStreak = [int]$State.RecoveryStreak + 1
          if ([int]$State.RecoveryStreak -ge $script:ControlRecoverConfirmCycles) {
            $newMax = [math]::Min($MaxCpu, $CurrentMax + 5)
            $action = 'Recover'
            $reason = '连续 2 个周期低功耗且负载充足，上升 5 个百分点'
            $State.RecoveryStreak = 0
          }
          else {
            $action = 'RecoveryPending'
            $reason = '满足恢复条件，等待连续第 2 个周期确认'
          }
        }
        else {
          $State.RecoveryStreak = 0
          $action = 'Hold'
          $reason = '处于保持区间'
        }
      }

      if ([int]$CurrentMax -gt $MinCpu -and [bool]$State.BasePowerExceedsLimit) {
        $State.BasePowerExceedsLimit = $false
        $State.BasePowerExceededAtUtc = ''
        $State.BasePowerAverageWatts = $null
        $basePowerCleared = $true
      }

      if ($newMax -ne $CurrentMax) {
        $State.StableStreak = 0
        $State.RecoveryStreak = 0
        $State.FloorOverStreak = 0
        $State.FloorClearStreak = 0
      }
      elseif ($action -eq 'Hold' -or $action -eq 'FloorOver' -or $action -eq 'FloorUnreachable') {
        $State.StableStreak = [int]$State.StableStreak + 1
        if ([int]$State.StableStreak -eq $script:ControlStableCycles) { $newlyStable = $true }
      }
      else {
        $State.StableStreak = 0
      }
    }
  }

  $State.LastAction = $action
  $State.LastActionReason = $reason
  $State.LastCpuBefore = [int]$CurrentMax
  $State.LastCpuAfter = [int]$newMax

  return [pscustomobject]@{
    OldCpu = [int]$CurrentMax
    NewCpu = [int]$newMax
    Delta = [int]($newMax - $CurrentMax)
    Action = $action
    Reason = $reason
    NotifyBasePower = [bool]$notifyBasePower
    BasePowerCleared = [bool]$basePowerCleared
    BasePowerExceedsLimit = [bool]$State.BasePowerExceedsLimit
    NewlyStable = [bool]$newlyStable
    StableStreak = [int]$State.StableStreak
    RecoveryStreak = [int]$State.RecoveryStreak
    FloorOverStreak = [int]$State.FloorOverStreak
    FloorClearStreak = [int]$State.FloorClearStreak
  }
}

function Read-ControlAlgorithmMemory {
  param([Parameter(Mandatory = $true)][string]$Path)
  if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return $null }
  try {
    $memory = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $memory) { return $null }
    return $memory
  }
  catch {
    return $null
  }
}

function Write-ControlAlgorithmMemory {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [int]$CpuMax,
    [double]$Cap,
    [double]$Target,
    [DateTime]$NowUtc = [DateTime]::UtcNow
  )
  $now = ConvertTo-ControlUtcTime -Value $NowUtc
  if ($null -eq $now) { $now = [DateTime]::UtcNow }
  $memory = [pscustomobject]@{
    Version = [int]$script:ControlMemoryVersion
    LastStableCpuMax = [int]$CpuMax
    StableAtUtc = $now.ToString('o')
    CapWatts = [double]$Cap
    TargetWatts = [double]$Target
  }
  Write-AtomicJsonFile -Path $Path -Object $memory
}

function Test-ControlMemoryReusable {
  param(
    [AllowNull()][object]$Memory,
    [double]$Cap,
    [double]$Target,
    [bool]$AutoAdjust = $true,
    [DateTime]$NowUtc = [DateTime]::UtcNow,
    [double]$MaxAgeHours = $script:ControlMemoryMaxAgeHours,
    [double]$TargetToleranceWatts = $script:ControlMemoryTargetToleranceWatts
  )
  if (-not $AutoAdjust) {
    return [pscustomobject]@{ Reusable = $false; CpuMax = 0; Reason = '自动调节已关闭' }
  }
  if ($null -eq $Memory) {
    return [pscustomobject]@{ Reusable = $false; CpuMax = 0; Reason = '无稳定上限记忆' }
  }
  $versionRaw = Get-SensorReadingPropertyValue -Object $Memory -Name 'Version'
  $version = 0
  if ($null -eq $versionRaw -or -not [int]::TryParse([string]$versionRaw, [ref]$version) -or $version -ne $script:ControlMemoryVersion) {
    return [pscustomobject]@{ Reusable = $false; CpuMax = 0; Reason = '记忆版本无效' }
  }
  $cpuRaw = Get-SensorReadingPropertyValue -Object $Memory -Name 'LastStableCpuMax'
  $cpuMax = 0
  if ($null -eq $cpuRaw -or -not [int]::TryParse([string]$cpuRaw, [ref]$cpuMax) -or $cpuMax -lt $script:ControlMinCpu -or $cpuMax -gt $script:ControlMaxCpu) {
    return [pscustomobject]@{ Reusable = $false; CpuMax = 0; Reason = '记忆中的 CPU 上限超出范围' }
  }
  $savedCap = ConvertTo-ControlFiniteDouble -Value (Get-SensorReadingPropertyValue -Object $Memory -Name 'CapWatts')
  if ($null -eq $savedCap -or [math]::Abs($savedCap - $Cap) -gt 0.001) {
    return [pscustomobject]@{ Reusable = $false; CpuMax = 0; Reason = '软上限与记忆不一致' }
  }
  $savedTarget = ConvertTo-ControlFiniteDouble -Value (Get-SensorReadingPropertyValue -Object $Memory -Name 'TargetWatts')
  if ($null -eq $savedTarget -or [math]::Abs($savedTarget - $Target) -gt $TargetToleranceWatts) {
    return [pscustomobject]@{ Reusable = $false; CpuMax = 0; Reason = '当前目标与记忆相差超过 1 W' }
  }
  $savedAt = ConvertTo-ControlUtcTime -Value (Get-SensorReadingPropertyValue -Object $Memory -Name 'StableAtUtc')
  $now = ConvertTo-ControlUtcTime -Value $NowUtc
  if ($null -eq $savedAt -or $null -eq $now) {
    return [pscustomobject]@{ Reusable = $false; CpuMax = 0; Reason = '记忆时间无效' }
  }
  $ageHours = ($now - $savedAt).TotalHours
  if ($ageHours -lt -0.1 -or $ageHours -gt $MaxAgeHours) {
    return [pscustomobject]@{ Reusable = $false; CpuMax = 0; Reason = '记忆超过 24 小时或时间异常' }
  }
  return [pscustomobject]@{ Reusable = $true; CpuMax = [int]$cpuMax; Reason = '可复用' }
}

function Get-GpuStateSignature {
  try {
    $devices = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop)
    if ($null -eq $devices -or $devices.Count -eq 0) { return $null }
    $parts = New-Object 'System.Collections.Generic.List[string]'
    foreach ($device in $devices) {
      $name = [string](Get-SensorReadingPropertyValue -Object $device -Name 'Name')
      if ([string]::IsNullOrWhiteSpace($name)) { continue }
      if ($name -match 'Microsoft Basic Display Adapter|Microsoft 基本显示适配器') { continue }
      $pnpId = [string](Get-SensorReadingPropertyValue -Object $device -Name 'PNPDeviceID')
      $status = [string](Get-SensorReadingPropertyValue -Object $device -Name 'Status')
      $errorCode = [string](Get-SensorReadingPropertyValue -Object $device -Name 'ConfigManagerErrorCode')
      $availability = [string](Get-SensorReadingPropertyValue -Object $device -Name 'Availability')
      $parts.Add(('{0}|{1}|{2}|{3}|{4}' -f $name, $pnpId, $status, $errorCode, $availability))
    }
    if ($parts.Count -eq 0) { return 'none' }
    $sorted = @($parts | Sort-Object)
    return ($sorted -join ';')
  }
  catch {
    return $null
  }
}