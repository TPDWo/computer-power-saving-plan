# SensorQuality.ps1
# 共享传感器读取、数据质量分类、状态机、状态文案和采样 CSV 记录。
# 约束：PowerOnline 仅只读显示，不用于自动启停或自动切换电源方案。

$script:SensorStaleSeconds = 20
$script:SensorQualityNormal = 'Normal'
$script:SensorQualityNoBattery = 'NoBattery'
$script:SensorQualityPluggedNoDischarge = 'PluggedNoDischarge'
$script:SensorQualityPartial = 'Partial'
$script:SensorQualityUnavailable = 'Unavailable'
$script:SensorQualityStale = 'Stale'
$script:SensorCsvRotateBytes = 2MB

function Get-SensorQualityText {
  param([string]$Quality)
  switch ([string]$Quality) {
    'Normal' { return '正常' }
    'NoBattery' { return '无电池' }
    'PluggedNoDischarge' { return '插电无放电' }
    'Partial' { return '传感器数据不完整' }
    'Unavailable' { return '传感器不可用' }
    'Stale' { return '数据已过期（超过20秒）' }
    default { return '传感器不可用' }
  }
}

function Get-SensorQualitySuffix {
  param([string]$Quality)
  switch ([string]$Quality) {
    'Normal' { return '' }
    'NoBattery' { return '无电池，暂不调节' }
    'PluggedNoDischarge' { return '插电中，无放电数据' }
    'Partial' { return '数据不完整，暂不调节' }
    'Unavailable' { return '传感器不可用，暂不调节' }
    'Stale' { return '数据已过期，暂不调节' }
    default { return '传感器不可用，暂不调节' }
  }
}

function Get-SensorReadingPropertyValue {
  param([AllowNull()][object]$Object, [string]$Name)
  if ($null -eq $Object -or [string]::IsNullOrWhiteSpace($Name)) { return $null }
  $prop = $Object.PSObject.Properties[$Name]
  if ($null -eq $prop) { return $null }
  return $prop.Value
}

function Get-SensorReadingDataQuality {
  param([AllowNull()][object]$Reading)
  if ($null -eq $Reading) { return $script:SensorQualityUnavailable }
  $quality = [string](Get-SensorReadingPropertyValue -Object $Reading -Name 'DataQuality')
  if ([string]::IsNullOrWhiteSpace($quality)) { return $script:SensorQualityNormal }
  return $quality
}

function Test-SensorReadingKnown {
  param([AllowNull()][object]$Reading, [string]$Name)
  if ($null -eq $Reading) { return $false }
  $flagName = switch ($Name) {
    'DischargeWatts' { 'DischargeKnown' }
    'RemainingWh' { 'RemainingKnown' }
    'ChargePercent' { 'ChargeKnown' }
    'CpuLoad' { 'CpuLoadKnown' }
    default { $Name + 'Known' }
  }
  $flagProp = $Reading.PSObject.Properties[$flagName]
  if ($null -ne $flagProp) { return [bool]$flagProp.Value }
  $value = Get-SensorReadingPropertyValue -Object $Reading -Name $Name
  return ($null -ne $value)
}

function Get-SensorMissingFieldsDisplayText {
  param([AllowNull()][object]$Reading)
  if ($null -eq $Reading) { return '无传感器读数' }
  $missing = @()
  $prop = $Reading.PSObject.Properties['MissingFields']
  if ($null -ne $prop -and $null -ne $prop.Value) { $missing = @($prop.Value) }
  $labels = New-Object 'System.Collections.Generic.List[string]'
  foreach ($field in $missing) {
    switch ([string]$field) {
      'DischargeWatts' { $labels.Add('放电功率') }
      'RemainingWh' { $labels.Add('剩余容量') }
      'ChargePercent' { $labels.Add('电量') }
      'CpuLoad' { $labels.Add('CPU负载') }
      default {
        if (-not [string]::IsNullOrWhiteSpace([string]$field)) { $labels.Add([string]$field) }
      }
    }
  }
  if ($labels.Count -gt 0) { return '缺失：' + ($labels -join '、') }
  $detail = [string](Get-SensorReadingPropertyValue -Object $Reading -Name 'DataQualityDetail')
  return $detail
}

function Get-RuntimeStatusText {
  param([AllowNull()][object]$State)
  if ($null -eq $State) { return '' }
  $target = 0.0
  $currentMax = 0
  $targetProp = $State.PSObject.Properties['TargetWatts']
  if ($null -ne $targetProp -and $null -ne $targetProp.Value) { $target = [double]$targetProp.Value }
  $maxProp = $State.PSObject.Properties['CurrentMax']
  if ($null -ne $maxProp -and $null -ne $maxProp.Value) { $currentMax = [int]$maxProp.Value }
  $base = '当前目标 {0:0.#} W · CPU 上限 {1}%' -f $target, $currentMax

  $quality = [string](Get-SensorReadingPropertyValue -Object $State -Name 'DataQuality')
  if ([string]::IsNullOrWhiteSpace($quality)) { $quality = $script:SensorQualityNormal }
  $suffixes = New-Object 'System.Collections.Generic.List[string]'
  if ($quality -ne $script:SensorQualityNormal) {
    $suffix = [string](Get-SensorReadingPropertyValue -Object $State -Name 'DataQualitySuffix')
    if ([string]::IsNullOrWhiteSpace($suffix)) { $suffix = Get-SensorQualitySuffix -Quality $quality }
    if (-not [string]::IsNullOrWhiteSpace($suffix)) { $suffixes.Add($suffix) }
  }
  $basePowerFlag = Get-SensorReadingPropertyValue -Object $State -Name 'BasePowerExceedsLimit'
  if ($null -ne $basePowerFlag -and [bool]$basePowerFlag) {
    $suffixes.Add('基础功耗超限')
  }
  if ($suffixes.Count -eq 0) { return $base }
  return ($base + ' · ' + ($suffixes -join ' · '))
}

function Get-SensorNumericProperty {
  param([AllowNull()][object]$Object, [string]$Name)
  if ($null -eq $Object) { return $null }
  $prop = $Object.PSObject.Properties[$Name]
  if ($null -eq $prop -or $null -eq $prop.Value) { return $null }
  try {
    $value = [double]$prop.Value
    if ([double]::IsNaN($value) -or [double]::IsInfinity($value)) { return $null }
    return $value
  }
  catch {
    return $null
  }
}

function Get-SensorBooleanProperty {
  param([AllowNull()][object]$Object, [string]$Name)
  if ($null -eq $Object) { return $null }
  $prop = $Object.PSObject.Properties[$Name]
  if ($null -eq $prop -or $null -eq $prop.Value) { return $null }
  $value = $prop.Value
  if ($value -is [bool]) { return [bool]$value }
  if ($value -is [string]) {
    $lower = $value.Trim().ToLowerInvariant()
    if ($lower -eq 'true' -or $lower -eq '1') { return $true }
    if ($lower -eq 'false' -or $lower -eq '0') { return $false }
  }
  try { return ([double]$value -ne 0) } catch { return $null }
}

function New-SensorReading {
  param(
    [AllowNull()][object]$DischargeWatts = $null,
    [AllowNull()][object]$RemainingWh = $null,
    [AllowNull()][object]$ChargePercent = $null,
    [AllowNull()][object]$CpuLoad = $null,
    [bool]$DischargeKnown = $false,
    [bool]$RemainingKnown = $false,
    [bool]$ChargeKnown = $false,
    [bool]$CpuLoadKnown = $false,
    [bool]$PowerOnlineKnown = $false,
    [AllowNull()][object]$PowerOnline = $null,
    [bool]$ChargingKnown = $false,
    [AllowNull()][object]$Charging = $null,
    [bool]$DischargingKnown = $false,
    [AllowNull()][object]$Discharging = $null,
    [int]$BatteryCount = 0,
    [AllowNull()][object]$MissingFields = @(),
    [string]$DataQuality = 'Unavailable',
    [string]$DataQualityText = '',
    [string]$DataQualitySuffix = '',
    [string]$DataQualityDetail = '',
    [DateTime]$TimestampUtc = [DateTime]::UtcNow
  )
  if ([string]::IsNullOrWhiteSpace($DataQualityText)) { $DataQualityText = Get-SensorQualityText -Quality $DataQuality }
  if ([string]::IsNullOrWhiteSpace($DataQualitySuffix)) { $DataQualitySuffix = Get-SensorQualitySuffix -Quality $DataQuality }
  $missing = @()
  if ($null -ne $MissingFields) {
    $missing = @($MissingFields | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
  }
  return [pscustomobject][ordered]@{
    TimestampUtc = $TimestampUtc.ToUniversalTime()
    DischargeWatts = $DischargeWatts
    RemainingWh = $RemainingWh
    ChargePercent = $ChargePercent
    CpuLoad = $CpuLoad
    DischargeKnown = [bool]$DischargeKnown
    RemainingKnown = [bool]$RemainingKnown
    ChargeKnown = [bool]$ChargeKnown
    CpuLoadKnown = [bool]$CpuLoadKnown
    PowerOnlineKnown = [bool]$PowerOnlineKnown
    PowerOnline = $PowerOnline
    ChargingKnown = [bool]$ChargingKnown
    Charging = $Charging
    DischargingKnown = [bool]$DischargingKnown
    Discharging = $Discharging
    BatteryCount = [int]$BatteryCount
    MissingFields = @($missing)
    DataQuality = [string]$DataQuality
    DataQualityText = $DataQualityText
    DataQualitySuffix = $DataQualitySuffix
    DataQualityDetail = $DataQualityDetail
  }
}

$script:BatteryFullCapacityCacheItems = $null
$script:BatteryFullCapacityCacheAtUtc = [DateTime]::MinValue
$script:BatteryFullCapacityCacheKey = ''
$script:BatteryFullCapacityCacheTtlSeconds = 300.0

function Reset-BatteryFullCapacityCache {
  $script:BatteryFullCapacityCacheItems = $null
  $script:BatteryFullCapacityCacheAtUtc = [DateTime]::MinValue
  $script:BatteryFullCapacityCacheKey = ''
}

function Get-CpuLoadReading {
  $result = [pscustomobject]@{
    Known = $false
    Value = $null
    Source = ''
    Error = ''
  }
  $errors = New-Object 'System.Collections.Generic.List[string]'

  try {
    $perfItems = @(Get-CimInstance -ClassName 'Win32_PerfFormattedData_PerfOS_Processor' -Filter "Name = '_Total'" -ErrorAction Stop)
    $total = $perfItems | Where-Object { [string]$_.Name -eq '_Total' } | Select-Object -First 1
    $value = Get-SensorNumericProperty -Object $total -Name 'PercentProcessorTime'
    if ($null -ne $value) {
      $clamped = [math]::Max(0.0, [math]::Min(100.0, $value))
      return [pscustomobject]@{
        Known = $true
        Value = [math]::Round($clamped, 1)
        Source = 'PerformanceCounter'
        Error = ''
      }
    }
    $errors.Add('性能计数器未返回 _Total.PercentProcessorTime')
  }
  catch {
    $errors.Add('性能计数器失败：' + $_.Exception.Message)
  }

  try {
    $processors = @(Get-CimInstance -ClassName 'Win32_Processor' -ErrorAction Stop)
    $loads = New-Object 'System.Collections.Generic.List[double]'
    foreach ($processor in $processors) {
      $load = Get-SensorNumericProperty -Object $processor -Name 'LoadPercentage'
      if ($null -ne $load) { $loads.Add([math]::Max(0.0, [math]::Min(100.0, $load))) }
    }
    if ($loads.Count -gt 0) {
      $sum = 0.0
      foreach ($l in $loads) { $sum += $l }
      $average = $sum / $loads.Count
      return [pscustomobject]@{
        Known = $true
        Value = [math]::Round($average, 1)
        Source = 'Win32_Processor'
        Error = ''
      }
    }
    $errors.Add('Win32_Processor 未返回 LoadPercentage')
  }
  catch {
    $errors.Add('Win32_Processor 失败：' + $_.Exception.Message)
  }

  $result.Error = ($errors -join '；')
  return $result
}

function Get-BatteryReading {
  $nowUtc = [DateTime]::UtcNow
  $statusOk = $false
  $statusError = ''
  $statusItems = @()
  try {
    $statusItems = @(Get-CimInstance -Namespace 'root/wmi' -ClassName 'BatteryStatus' -ErrorAction Stop)
    $statusOk = $true
  }
  catch {
    $statusError = $_.Exception.Message
  }

  $cpu = Get-CpuLoadReading
  $missing = New-Object 'System.Collections.Generic.List[string]'
  if (-not $statusOk) {
    $missing.Add('DischargeWatts')
    $missing.Add('RemainingWh')
    $missing.Add('ChargePercent')
    if (-not $cpu.Known) { $missing.Add('CpuLoad') }
    return New-SensorReading -CpuLoad $cpu.Value -CpuLoadKnown ([bool]$cpu.Known) -BatteryCount 0 -MissingFields $missing.ToArray() -DataQuality 'Unavailable' -DataQualityDetail ('电池状态查询失败：' + $statusError) -TimestampUtc $nowUtc
  }

  if ($statusItems.Count -eq 0) {
    $infoOk = $false
    $infoError = ''
    $infoItems = @()
    try {
      $infoItems = @(Get-CimInstance -ClassName 'Win32_Battery' -ErrorAction Stop)
      $infoOk = $true
    }
    catch {
      $infoError = $_.Exception.Message
    }
    if ($infoOk -and $infoItems.Count -eq 0) {
      return New-SensorReading -CpuLoad $cpu.Value -CpuLoadKnown ([bool]$cpu.Known) -BatteryCount 0 -DataQuality 'NoBattery' -DataQualityDetail '未检测到电池' -TimestampUtc $nowUtc
    }
    $missing.Add('DischargeWatts')
    $missing.Add('RemainingWh')
    $missing.Add('ChargePercent')
    if (-not $cpu.Known) { $missing.Add('CpuLoad') }
    $detail = if ($infoOk) { '电池状态接口未返回数据，但 Win32_Battery 检测到电池' } else { '无法确认电池状态：' + $infoError }
    return New-SensorReading -CpuLoad $cpu.Value -CpuLoadKnown ([bool]$cpu.Known) -BatteryCount ([int]$infoItems.Count) -MissingFields $missing.ToArray() -DataQuality 'Unavailable' -DataQualityDetail $detail -TimestampUtc $nowUtc
  }

  $instanceNames = New-Object 'System.Collections.Generic.List[string]'
  foreach ($battery in $statusItems) {
    $nameVal = [string](Get-SensorReadingPropertyValue -Object $battery -Name 'InstanceName')
    $instanceNames.Add($nameVal.Trim().ToLowerInvariant())
  }
  $instanceNames.Sort()
  $instanceKey = ($instanceNames -join '|')

  $fullItems = @()
  $cacheAge = ($nowUtc - $script:BatteryFullCapacityCacheAtUtc).TotalSeconds
  $cacheValid = ($null -ne $script:BatteryFullCapacityCacheItems) -and
    ($script:BatteryFullCapacityCacheKey -eq $instanceKey) -and
    ($cacheAge -ge -5.0) -and
    ($cacheAge -lt $script:BatteryFullCapacityCacheTtlSeconds)
  if ($cacheValid) {
    $fullItems = @($script:BatteryFullCapacityCacheItems)
  }
  else {
    try {
      $fullItems = @(Get-CimInstance -Namespace 'root/wmi' -ClassName 'BatteryFullChargedCapacity' -ErrorAction Stop)
      if ($fullItems.Count -gt 0) {
        $script:BatteryFullCapacityCacheItems = $fullItems
        $script:BatteryFullCapacityCacheAtUtc = $nowUtc
        $script:BatteryFullCapacityCacheKey = $instanceKey
      }
    }
    catch {
      $fullItems = @()
    }
  }

  $dischargeSum = 0.0
  $dischargeCount = 0
  $remainingSum = 0.0
  $remainingCount = 0
  $onlineKnownCount = 0
  $onlineAny = $false
  $chargingKnownCount = 0
  $chargingAny = $false
  $dischargingKnownCount = 0
  $dischargingAny = $false

  $fullCapacityByName = @{}
  foreach ($item in $fullItems) {
    $instanceName = [string](Get-SensorReadingPropertyValue -Object $item -Name 'InstanceName')
    $capacity = Get-SensorNumericProperty -Object $item -Name 'FullChargedCapacity'
    if (-not [string]::IsNullOrWhiteSpace($instanceName) -and $null -ne $capacity -and $capacity -ge 0) {
      $key = $instanceName.Trim().ToLowerInvariant()
      if ($fullCapacityByName.ContainsKey($key)) { $fullCapacityByName[$key] = [double]$fullCapacityByName[$key] + $capacity }
      else { $fullCapacityByName[$key] = $capacity }
    }
  }

  $fullCapacityTotal = 0.0
  $allFullCapacitiesMatched = $true
  foreach ($battery in $statusItems) {
    $rate = Get-SensorNumericProperty -Object $battery -Name 'DischargeRate'
    if ($null -ne $rate -and $rate -ge 0) {
      $dischargeSum += ($rate / 1000.0)
      $dischargeCount += 1
    }
    $capacity = Get-SensorNumericProperty -Object $battery -Name 'RemainingCapacity'
    if ($null -ne $capacity -and $capacity -ge 0) {
      $remainingSum += ($capacity / 1000.0)
      $remainingCount += 1
    }

    $online = Get-SensorBooleanProperty -Object $battery -Name 'PowerOnline'
    if ($null -ne $online) {
      $onlineKnownCount += 1
      if ($online) { $onlineAny = $true }
    }
    $charging = Get-SensorBooleanProperty -Object $battery -Name 'Charging'
    if ($null -ne $charging) {
      $chargingKnownCount += 1
      if ($charging) { $chargingAny = $true }
    }
    $discharging = Get-SensorBooleanProperty -Object $battery -Name 'Discharging'
    if ($null -ne $discharging) {
      $dischargingKnownCount += 1
      if ($discharging) { $dischargingAny = $true }
    }

    $instanceName = [string](Get-SensorReadingPropertyValue -Object $battery -Name 'InstanceName')
    if ([string]::IsNullOrWhiteSpace($instanceName)) {
      $allFullCapacitiesMatched = $false
    }
    else {
      $key = $instanceName.Trim().ToLowerInvariant()
      if ($fullCapacityByName.ContainsKey($key)) {
        $fullCapacityTotal += [double]$fullCapacityByName[$key]
      }
      else {
        $allFullCapacitiesMatched = $false
      }
    }
  }

  $batteryCount = $statusItems.Count
  $dischargeKnown = ($dischargeCount -eq $batteryCount -and $dischargeCount -gt 0)
  $remainingKnown = ($remainingCount -eq $batteryCount -and $remainingCount -gt 0)
  $dischargeWatts = if ($dischargeKnown) { [math]::Round($dischargeSum, 1) } else { $null }
  $remainingWh = if ($remainingKnown) { [math]::Round($remainingSum, 1) } else { $null }
  $powerOnlineKnown = ($onlineKnownCount -gt 0)
  $powerOnline = if ($powerOnlineKnown) { [bool]$onlineAny } else { $null }
  $chargingKnown = ($chargingKnownCount -gt 0)
  $charging = if ($chargingKnown) { [bool]$chargingAny } else { $null }
  $dischargingKnown = ($dischargingKnownCount -gt 0)
  $discharging = if ($dischargingKnown) { [bool]$dischargingAny } else { $null }

  $chargeValue = $null
  $chargeKnown = $false
  if ($remainingKnown -and $allFullCapacitiesMatched -and $fullCapacityTotal -gt 0) {
    $percent = (($remainingSum * 1000.0) / $fullCapacityTotal) * 100.0
    $chargeValue = [math]::Round([math]::Max(0.0, [math]::Min(100.0, $percent)), 1)
    $chargeKnown = $true
  }
  else {
    $infoOk = $false
    $infoItems = @()
    try {
      $infoItems = @(Get-CimInstance -ClassName 'Win32_Battery' -ErrorAction Stop)
      $infoOk = $true
    }
    catch {
      $infoItems = @()
    }
    if ($infoOk) {
      $estimates = New-Object 'System.Collections.Generic.List[double]'
      foreach ($info in $infoItems) {
        $estimated = Get-SensorNumericProperty -Object $info -Name 'EstimatedChargeRemaining'
        if ($null -ne $estimated -and $estimated -ge 0 -and $estimated -le 100) { $estimates.Add($estimated) }
      }
      if ($estimates.Count -gt 0) {
        $sumEst = 0.0
        foreach ($est in $estimates) { $sumEst += $est }
        $chargeValue = [math]::Round(($sumEst / $estimates.Count), 1)
        $chargeKnown = $true
      }
    }
  }

  if (-not $dischargeKnown) { $missing.Add('DischargeWatts') }
  if (-not $remainingKnown) { $missing.Add('RemainingWh') }
  if (-not $chargeKnown) { $missing.Add('ChargePercent') }
  if (-not $cpu.Known) { $missing.Add('CpuLoad') }

  $anyBatteryMetricKnown = ($dischargeKnown -or $remainingKnown -or $chargeKnown)
  $quality = $script:SensorQualityPartial
  $detail = ''
  if (-not $anyBatteryMetricKnown) {
    $quality = $script:SensorQualityUnavailable
    $detail = '电池传感器字段不可用'
  }
  elseif ($missing.Count -gt 0) {
    $quality = $script:SensorQualityPartial
    $detail = ''
  }
  elseif (($powerOnlineKnown -and $powerOnline) -or ($chargingKnown -and $charging)) {
    if ($dischargeWatts -le 0.5) {
      $quality = $script:SensorQualityPluggedNoDischarge
      $detail = '插电或充电中，无放电数据'
    }
    else {
      $quality = $script:SensorQualityNormal
    }
  }
  elseif ($dischargeWatts -gt 0) {
    $quality = $script:SensorQualityNormal
  }
  elseif ($dischargingKnown -and $discharging) {
    $quality = $script:SensorQualityPartial
    $detail = '正在放电但放电功率无效或为0'
  }
  elseif (-not $powerOnlineKnown) {
    $quality = $script:SensorQualityPartial
    $detail = '未检测到放电且供电状态未知'
  }
  else {
    $quality = $script:SensorQualityPartial
    $detail = '电池供电但未检测到有效放电功率'
  }

  return New-SensorReading `
    -DischargeWatts $dischargeWatts -RemainingWh $remainingWh -ChargePercent $chargeValue -CpuLoad $cpu.Value `
    -DischargeKnown $dischargeKnown -RemainingKnown $remainingKnown -ChargeKnown $chargeKnown -CpuLoadKnown ([bool]$cpu.Known) `
    -PowerOnlineKnown $powerOnlineKnown -PowerOnline $powerOnline `
    -ChargingKnown $chargingKnown -Charging $charging `
    -DischargingKnown $dischargingKnown -Discharging $discharging `
    -BatteryCount $batteryCount -MissingFields $missing.ToArray() `
    -DataQuality $quality -DataQualityDetail $detail -TimestampUtc $nowUtc
}

function New-SensorQualityState {
  return @{
    LastCompleteAtUtc = $null
    ConsecutiveAbnormal = 0
  }
}

function Set-SensorReadingMember {
  param([object]$Object, [string]$Name, [AllowNull()][object]$Value)
  $prop = $Object.PSObject.Properties[$Name]
  if ($null -eq $prop) {
    $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
  }
  else {
    $Object.$Name = $Value
  }
}

function Get-ManagedBatteryReading {
  param(
    [Parameter(Mandatory = $true)][hashtable]$SensorState,
    [AllowNull()][object]$Reading,
    [DateTime]$NowUtc = [DateTime]::UtcNow
  )
  $now = $NowUtc
  if ($now.Kind -eq [DateTimeKind]::Unspecified) {
    $now = [DateTime]::SpecifyKind($now, [DateTimeKind]::Utc)
  }
  $now = $now.ToUniversalTime()

  if ($null -eq $Reading) {
    $Reading = New-SensorReading -MissingFields @('DischargeWatts', 'RemainingWh', 'ChargePercent', 'CpuLoad') -DataQuality 'Unavailable' -DataQualityDetail '未返回传感器读数' -TimestampUtc $now
  }
  if ($null -eq $SensorState['LastCompleteAtUtc']) { $SensorState['LastCompleteAtUtc'] = $null }
  if ($null -eq $SensorState['ConsecutiveAbnormal']) { $SensorState['ConsecutiveAbnormal'] = 0 }

  $rawQuality = Get-SensorReadingDataQuality -Reading $Reading
  $effectiveQuality = $rawQuality
  $clearRecent = $false
  $completeValid = ($rawQuality -eq $script:SensorQualityNormal -or $rawQuality -eq $script:SensorQualityPluggedNoDischarge)

  if ($completeValid) {
    $SensorState['LastCompleteAtUtc'] = $now
    $SensorState['ConsecutiveAbnormal'] = 0
  }
  elseif ($rawQuality -eq $script:SensorQualityNoBattery) {
    $SensorState['ConsecutiveAbnormal'] = 0
    $clearRecent = $true
  }
  else {
    $SensorState['ConsecutiveAbnormal'] = [int]$SensorState['ConsecutiveAbnormal'] + 1
    $isStale = $false
    if ($null -ne $SensorState['LastCompleteAtUtc']) {
      $lastComplete = [DateTime]$SensorState['LastCompleteAtUtc']
      if ($lastComplete.Kind -eq [DateTimeKind]::Unspecified) {
        $lastComplete = [DateTime]::SpecifyKind($lastComplete, [DateTimeKind]::Utc)
      }
      if (($now - $lastComplete.ToUniversalTime()).TotalSeconds -gt $script:SensorStaleSeconds) { $isStale = $true }
    }
    if ($isStale) { $effectiveQuality = $script:SensorQualityStale }
    else { $effectiveQuality = $rawQuality }
    $clearRecent = ($isStale -or [int]$SensorState['ConsecutiveAbnormal'] -ge 2)
  }

  Set-SensorReadingMember -Object $Reading -Name 'DataQuality' -Value $effectiveQuality
  Set-SensorReadingMember -Object $Reading -Name 'DataQualityText' -Value (Get-SensorQualityText -Quality $effectiveQuality)
  Set-SensorReadingMember -Object $Reading -Name 'DataQualitySuffix' -Value (Get-SensorQualitySuffix -Quality $effectiveQuality)
  Set-SensorReadingMember -Object $Reading -Name 'ConsecutiveAbnormal' -Value ([int]$SensorState['ConsecutiveAbnormal'])
  Set-SensorReadingMember -Object $Reading -Name 'ClearRecent' -Value ([bool]$clearRecent)
  return $Reading
}

function ConvertTo-SensorCsvField {
  param([AllowNull()][object]$Value)
  if ($null -eq $Value) { return '' }
  $text = [string]$Value
  if ($text -match '[",\r\n]') { return '"' + ($text -replace '"', '""') + '"' }
  return $text
}

function Get-SensorCsvNumber {
  param([AllowNull()][object]$Reading, [string]$Name, [string]$Format = '0.###')
  if (-not (Test-SensorReadingKnown -Reading $Reading -Name $Name)) { return '' }
  $value = Get-SensorReadingPropertyValue -Object $Reading -Name $Name
  if ($null -eq $value) { return '' }
  try {
    return ([double]$value).ToString($Format, [System.Globalization.CultureInfo]::InvariantCulture)
  }
  catch {
    return ''
  }
}

function Format-SensorSampleCsvRow {
  param(
    [Parameter(Mandatory = $true)][object]$Reading,
    [AllowNull()][object]$AverageWatts = $null,
    [int]$RecentSamples = 0,
    [double]$TargetWatts = 0.0,
    [double]$CapWatts = 18.0,
    [int]$CurrentMax = 0
  )
  $inv = [System.Globalization.CultureInfo]::InvariantCulture
  $timestamp = Get-SensorReadingPropertyValue -Object $Reading -Name 'TimestampUtc'
  $timestampText = if ($timestamp -is [DateTime]) { ([DateTime]$timestamp).ToUniversalTime().ToString('o') } elseif ($null -ne $timestamp) { [string]$timestamp } else { [DateTime]::UtcNow.ToString('o') }
  $quality = Get-SensorReadingDataQuality -Reading $Reading
  $powerKnown = Test-SensorReadingKnown -Reading $Reading -Name 'PowerOnline'
  $powerValue = if ($powerKnown) { [string]([bool](Get-SensorReadingPropertyValue -Object $Reading -Name 'PowerOnline')) } else { '' }
  $batteryCountValue = Get-SensorReadingPropertyValue -Object $Reading -Name 'BatteryCount'
  $batteryCount = if ($null -eq $batteryCountValue) { 0 } else { [int]$batteryCountValue }
  $missingProp = $Reading.PSObject.Properties['MissingFields']
  $missingText = if ($null -ne $missingProp -and $null -ne $missingProp.Value) { (@($missingProp.Value) -join ';') } else { '' }
  $averageText = if ($null -ne $AverageWatts) {
    try { ([double]$AverageWatts).ToString('0.###', $inv) } catch { '' }
  } else { '' }

  $fields = @(
    (ConvertTo-SensorCsvField $timestampText),
    (ConvertTo-SensorCsvField $quality),
    (ConvertTo-SensorCsvField (Get-SensorQualityText -Quality $quality)),
    (ConvertTo-SensorCsvField $powerValue),
    (ConvertTo-SensorCsvField ([string]$powerKnown)),
    (ConvertTo-SensorCsvField $batteryCount),
    (ConvertTo-SensorCsvField (Get-SensorCsvNumber -Reading $Reading -Name 'DischargeWatts')),
    (ConvertTo-SensorCsvField (Get-SensorCsvNumber -Reading $Reading -Name 'RemainingWh')),
    (ConvertTo-SensorCsvField (Get-SensorCsvNumber -Reading $Reading -Name 'ChargePercent')),
    (ConvertTo-SensorCsvField (Get-SensorCsvNumber -Reading $Reading -Name 'CpuLoad')),
    (ConvertTo-SensorCsvField $averageText),
    (ConvertTo-SensorCsvField $RecentSamples),
    (ConvertTo-SensorCsvField $TargetWatts.ToString('0.##', $inv)),
    (ConvertTo-SensorCsvField $CapWatts.ToString('0.##', $inv)),
    (ConvertTo-SensorCsvField $CurrentMax),
    (ConvertTo-SensorCsvField $missingText)
  )
  return ($fields -join ',') + "`r`n"
}

function Write-SensorSampleCsvLines {
  param(
    [Parameter(Mandatory = $true)][string]$LogDir,
    [Parameter(Mandatory = $true)][string[]]$Rows
  )
  try {
    if ($null -eq $Rows -or $Rows.Count -eq 0) { return $true }
    if (-not [System.IO.Directory]::Exists($LogDir)) {
      [void][System.IO.Directory]::CreateDirectory($LogDir)
    }
    $path = Join-Path $LogDir 'sensor-samples.csv'
    $oldPath = Join-Path $LogDir 'sensor-samples.old.csv'
    try {
      if ([System.IO.File]::Exists($path) -and ([System.IO.FileInfo]::new($path).Length -gt $script:SensorCsvRotateBytes)) {
        try { Move-Item -LiteralPath $path -Destination $oldPath -Force -ErrorAction Stop }
        catch { }
      }
    }
    catch { }

    $header = 'TimestampUtc,DataQuality,DataQualityText,PowerOnline,PowerOnlineKnown,BatteryCount,DischargeWatts,RemainingWh,ChargePercent,CpuLoad,AverageWatts,RecentSamples,TargetWatts,CapWatts,CurrentMax,MissingFields' + "`r`n"
    $body = -join $Rows
    $writeText = $body
    if (-not [System.IO.File]::Exists($path) -or ([System.IO.FileInfo]::new($path).Length -eq 0)) {
      $writeText = $header + $body
    }
    $encoding = New-Object System.Text.UTF8Encoding($true)
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
      try {
        [System.IO.File]::AppendAllText($path, $writeText, $encoding)
        return $true
      }
      catch {
        if ($attempt -lt 2) { Start-Sleep -Milliseconds 30 }
      }
    }
    return $false
  }
  catch {
    return $false
  }
}

function Write-SensorSampleCsv {
  param(
    [Parameter(Mandatory = $true)][string]$LogDir,
    [Parameter(Mandatory = $true)][object]$Reading,
    [AllowNull()][object]$AverageWatts = $null,
    [int]$RecentSamples = 0,
    [double]$TargetWatts = 0.0,
    [double]$CapWatts = 18.0,
    [int]$CurrentMax = 0
  )
  try {
    $row = Format-SensorSampleCsvRow -Reading $Reading -AverageWatts $AverageWatts -RecentSamples $RecentSamples -TargetWatts $TargetWatts -CapWatts $CapWatts -CurrentMax $CurrentMax
    return (Write-SensorSampleCsvLines -LogDir $LogDir -Rows @($row))
  }
  catch {
    return $false
  }
}