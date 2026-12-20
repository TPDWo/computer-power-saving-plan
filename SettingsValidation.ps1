# SettingsValidation.ps1
# 供界面脚本与后台 worker 共用，确保输入、粘贴、配置读取使用同一套瓦数规则。

$script:WattsMin = 5.0
$script:WattsMax = 100.0
$script:WattsMaxDecimals = 1
$script:WattsDefault = 18.0
$script:WattsMaxTextLength = 6

function Format-Watts {
  param([double]$Value)
  $format = if ($script:WattsMaxDecimals -gt 0) { '0.' + ('#' * $script:WattsMaxDecimals) } else { '0' }
  return $Value.ToString($format, [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-WattsFormatHint {
  return ('请输入 {0}–{1} W 的数字，最多 {2} 位小数。' -f (Format-Watts $script:WattsMin), (Format-Watts $script:WattsMax), $script:WattsMaxDecimals)
}

function Get-WattsRangeError {
  return ('数值超出范围，请输入 {0}–{1} W。' -f (Format-Watts $script:WattsMin), (Format-Watts $script:WattsMax))
}

function Test-WattsTypingText {
  param([string]$Text)
  if ($null -eq $Text) { $Text = '' }
  $pattern = '^(?:[0-9]{1,3}(?:\.[0-9]{0,' + $script:WattsMaxDecimals + '})?)?$'
  return ($Text -match $pattern)
}

function Test-WattsText {
  param([string]$Text, [ref]$Reason)
  if ($null -ne $Reason) { $Reason.Value = '' }
  if ($null -eq $Text) {
    if ($null -ne $Reason) { $Reason.Value = Get-WattsFormatHint }
    return $false
  }
  $trimmed = $Text.Trim(' ')
  if ($trimmed.Length -eq 0) {
    if ($null -ne $Reason) { $Reason.Value = '请输入瓦数。' }
    return $false
  }
  $pattern = '^[0-9]{1,3}(?:\.[0-9]{1,' + $script:WattsMaxDecimals + '})?$'
  if ($trimmed -notmatch $pattern) {
    if ($null -ne $Reason) { $Reason.Value = Get-WattsFormatHint }
    return $false
  }
  return $true
}

function Test-ValidWattsValue {
  param([double]$Value, [ref]$Reason)
  if ($null -ne $Reason) { $Reason.Value = '' }
  if ([double]::IsNaN($Value) -or [double]::IsInfinity($Value)) {
    if ($null -ne $Reason) { $Reason.Value = Get-WattsFormatHint }
    return $false
  }
  $rounded = [math]::Round($Value, $script:WattsMaxDecimals, [System.MidpointRounding]::AwayFromZero)
  if ([math]::Abs($rounded - $Value) -gt 1e-9) {
    if ($null -ne $Reason) { $Reason.Value = ('最多允许 {0} 位小数。' -f $script:WattsMaxDecimals) }
    return $false
  }
  if ($Value -lt $script:WattsMin -or $Value -gt $script:WattsMax) {
    if ($null -ne $Reason) { $Reason.Value = Get-WattsRangeError }
    return $false
  }
  return $true
}

function ConvertTo-ValidWatts {
  param([string]$Text, [ref]$Value, [ref]$Reason)
  if ($null -ne $Value) { $Value.Value = 0.0 }
  if ($null -ne $Reason) { $Reason.Value = '' }
  if ($null -eq $Text) {
    if ($null -ne $Reason) { $Reason.Value = Get-WattsFormatHint }
    return $false
  }
  $trimmed = $Text.Trim(' ')
  if ($trimmed.Length -eq 0) {
    if ($null -ne $Reason) { $Reason.Value = '请输入瓦数。' }
    return $false
  }
  $formatReason = ''
  if (-not (Test-WattsText -Text $trimmed -Reason ([ref]$formatReason))) {
    if ($null -ne $Reason) { $Reason.Value = $formatReason }
    return $false
  }
  try {
    $parsed = [double]::Parse(
      $trimmed,
      [System.Globalization.NumberStyles]::AllowDecimalPoint,
      [System.Globalization.CultureInfo]::InvariantCulture
    )
  }
  catch {
    if ($null -ne $Reason) { $Reason.Value = Get-WattsFormatHint }
    return $false
  }
  $valueReason = ''
  if (-not (Test-ValidWattsValue -Value $parsed -Reason ([ref]$valueReason))) {
    if ($null -ne $Reason) { $Reason.Value = $valueReason }
    return $false
  }
  $normalized = [math]::Round($parsed, $script:WattsMaxDecimals, [System.MidpointRounding]::AwayFromZero)
  if ($null -ne $Value) { $Value.Value = $normalized }
  return $true
}

$script:PowerSettingsCurrentSchemaVersion = 2

function Get-PowerSettingsPropertyValue {
  param([AllowNull()][object]$Object, [string]$Name)
  if ($null -eq $Object -or [string]::IsNullOrWhiteSpace($Name)) { return $null }
  $property = $Object.PSObject.Properties[$Name]
  if ($null -eq $property) { return $null }
  return $property.Value
}

function ConvertTo-PowerSettingsInteger {
  param([AllowNull()][object]$Value, [ref]$Parsed)
  if ($null -ne $Parsed) { $Parsed.Value = 0 }
  if ($null -eq $Value -or $Value -is [bool]) { return $false }
  try {
    $numeric = [double]$Value
    if ([double]::IsNaN($numeric) -or [double]::IsInfinity($numeric)) { return $false }
    if ($numeric -lt 0 -or $numeric -gt 2147483647) { return $false }
    if ([math]::Abs($numeric - [math]::Floor($numeric)) -gt 1e-9) { return $false }
    if ($null -ne $Parsed) { $Parsed.Value = [int]$numeric }
    return $true
  }
  catch {
    return $false
  }
}

function Read-PowerSettingsFile {
  param([Parameter(Mandatory = $true)][string]$Path)
  $result = [pscustomobject]@{
    Success = $false
    FileExists = $false
    SchemaVersion = 1
    Revision = 0
    MaximumTargetWatts = 0.0
    AutoAdjust = $true
    IsCustom = $false
    UpdatedAt = ''
    ErrorMessage = ''
  }
  if ([string]::IsNullOrWhiteSpace($Path)) {
    $result.ErrorMessage = '配置文件路径为空。'
    return $result
  }
  try {
    $savedText = Read-SharedTextFile -Path $Path
    if ($null -eq $savedText) {
      $result.FileExists = $false
      $result.ErrorMessage = '功耗设置文件不存在。'
      return $result
    }
    $result.FileExists = $true
    if ([string]::IsNullOrWhiteSpace($savedText)) { throw '配置文件内容为空。' }
    $saved = $savedText | ConvertFrom-Json
    if ($null -eq $saved) { throw '配置文件内容为空。' }

    $revisionValue = 0
    $hasRevision = $false
    $revisionRaw = Get-PowerSettingsPropertyValue -Object $saved -Name 'Revision'
    if ($null -ne $revisionRaw) {
      $parsedRevision = 0
      if (-not (ConvertTo-PowerSettingsInteger -Value $revisionRaw -Parsed ([ref]$parsedRevision))) {
        throw '修订号字段无效。'
      }
      $revisionValue = [int]$parsedRevision
      $hasRevision = $true
    }
    $result.Revision = $revisionValue

    $schema = 1
    $schemaRaw = Get-PowerSettingsPropertyValue -Object $saved -Name 'SchemaVersion'
    if ($null -ne $schemaRaw) {
      $parsedSchema = 0
      if (-not (ConvertTo-PowerSettingsInteger -Value $schemaRaw -Parsed ([ref]$parsedSchema)) -or $parsedSchema -lt 1) {
        throw '配置架构版本无效。'
      }
      if ($parsedSchema -gt $script:PowerSettingsCurrentSchemaVersion) {
        throw ('配置架构版本过新（{0}），当前程序最高支持 {1}。' -f $parsedSchema, $script:PowerSettingsCurrentSchemaVersion)
      }
      $schema = [int]$parsedSchema
    }
    $result.SchemaVersion = $schema
    if ($schema -ge 2 -and -not $hasRevision) {
      throw '新架构配置缺少修订号字段。'
    }
    if ($schema -ge 2 -and $revisionValue -lt 1) {
      throw '新架构配置的修订号必须为正整数。'
    }

    $rawWatts = Get-PowerSettingsPropertyValue -Object $saved -Name 'MaximumTargetWatts'
    if ($null -eq $rawWatts) { throw '缺少瓦数字段。' }
    $parsedWatts = 0.0
    $reason = ''
    $wattsValid = $false
    if ($rawWatts -is [string]) {
      $wattsValid = ConvertTo-ValidWatts -Text $rawWatts -Value ([ref]$parsedWatts) -Reason ([ref]$reason)
    }
    else {
      try {
        $parsedWatts = [double]$rawWatts
        $wattsValid = Test-ValidWattsValue -Value $parsedWatts -Reason ([ref]$reason)
      }
      catch {
        $wattsValid = $false
        $reason = Get-WattsFormatHint
      }
    }
    if (-not $wattsValid) { throw ('瓦数无效：' + $reason) }
    $normalizedWatts = [math]::Round($parsedWatts, $script:WattsMaxDecimals, [System.MidpointRounding]::AwayFromZero)

    $auto = $true
    $autoRaw = Get-PowerSettingsPropertyValue -Object $saved -Name 'AutoAdjust'
    if ($null -ne $autoRaw) {
      if ($autoRaw -is [bool]) {
        $auto = [bool]$autoRaw
      }
      elseif ($autoRaw -is [string] -and $autoRaw -match '^(?i:true|false)$') {
        $auto = [bool]::Parse($autoRaw)
      }
      else {
        throw '自动调节字段无效。'
      }
    }

    $isCustom = ($normalizedWatts -lt 12 -or $normalizedWatts -gt 24 -or ([math]::Abs($normalizedWatts - [math]::Floor($normalizedWatts)) -gt 1e-9) -or (([int][math]::Round($normalizedWatts) % 2) -ne 0))
    $customRaw = Get-PowerSettingsPropertyValue -Object $saved -Name 'IsCustom'
    if ($customRaw -is [bool]) {
      $isCustom = [bool]$customRaw
    }
    elseif ($customRaw -is [string] -and $customRaw -match '^(?i:true|false)$') {
      $isCustom = [bool]::Parse($customRaw)
    }

    $updatedAt = Get-PowerSettingsPropertyValue -Object $saved -Name 'UpdatedAt'
    if ($null -ne $updatedAt) { $result.UpdatedAt = [string]$updatedAt }

    $result.MaximumTargetWatts = $normalizedWatts
    $result.AutoAdjust = $auto
    $result.IsCustom = $isCustom
    $result.Success = $true
    $result.ErrorMessage = ''
    return $result
  }
  catch {
    $result.Success = $false
    $result.ErrorMessage = $_.Exception.Message
    return $result
  }
}

function Get-NextPowerSettingsRevision {
  param([Parameter(Mandatory = $true)][string]$Path)
  $current = Read-PowerSettingsFile -Path $Path
  if ($current.Success) {
    return [int]($current.Revision + 1)
  }
  return 1
}

function Save-PowerSettingsFile {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][double]$MaximumTargetWatts,
    [Parameter(Mandatory = $true)][bool]$AutoAdjust,
    [bool]$IsCustom = $false
  )
  $reason = ''
  if (-not (Test-ValidWattsValue -Value $MaximumTargetWatts -Reason ([ref]$reason))) {
    throw ('功耗设置无效：' + $reason)
  }
  $normalized = [math]::Round($MaximumTargetWatts, $script:WattsMaxDecimals, [System.MidpointRounding]::AwayFromZero)
  $revision = Get-NextPowerSettingsRevision -Path $Path
  $settings = [pscustomobject]@{
    SchemaVersion = $script:PowerSettingsCurrentSchemaVersion
    Revision = [int]$revision
    MaximumTargetWatts = $normalized
    AutoAdjust = $AutoAdjust
    IsCustom = $IsCustom
    UpdatedAt = [DateTimeOffset]::Now.ToString('o')
  }
  Write-AtomicJsonFile -Path $Path -Object $settings
  return $settings
}

function Test-PowerSettingsHasReceipt {
  param([AllowNull()][object]$State)
  if ($null -eq $State) { return $false }
  $revisionRaw = Get-PowerSettingsPropertyValue -Object $State -Name 'AppliedConfigRevision'
  $schemaRaw = Get-PowerSettingsPropertyValue -Object $State -Name 'AppliedConfigSchemaVersion'
  if ($null -eq $revisionRaw -or $null -eq $schemaRaw) { return $false }
  $parsedRevision = 0
  $parsedSchema = 0
  if (-not (ConvertTo-PowerSettingsInteger -Value $revisionRaw -Parsed ([ref]$parsedRevision))) { return $false }
  if (-not (ConvertTo-PowerSettingsInteger -Value $schemaRaw -Parsed ([ref]$parsedSchema))) { return $false }
  return $true
}

function Test-PowerSettingsReceiptMatches {
  param([object]$Settings, [AllowNull()][object]$State)
  if ($null -eq $Settings -or -not [bool]$Settings.Success) { return $false }
  if ($null -eq $State) { return $false }
  if (-not (Test-PowerSettingsHasReceipt -State $State)) { return $false }
  try {
    $appliedRevision = [int](Get-PowerSettingsPropertyValue -Object $State -Name 'AppliedConfigRevision')
    $appliedSchema = [int](Get-PowerSettingsPropertyValue -Object $State -Name 'AppliedConfigSchemaVersion')
    $stateWatts = [double](Get-PowerSettingsPropertyValue -Object $State -Name 'MaximumTargetWatts')
    $stateAuto = [bool](Get-PowerSettingsPropertyValue -Object $State -Name 'AutoAdjust')
  }
  catch {
    return $false
  }
  if ($appliedRevision -ne [int]$Settings.Revision) { return $false }
  if ($appliedSchema -ne [int]$Settings.SchemaVersion) { return $false }
  if ([math]::Abs($stateWatts - [double]$Settings.MaximumTargetWatts) -gt 1e-9) { return $false }
  if ($stateAuto -ne [bool]$Settings.AutoAdjust) { return $false }
  return $true
}

function ConvertTo-PowerSettingsUtcDateTime {
  param([AllowNull()][object]$Value)
  if ($null -eq $Value) { return $null }
  if ($Value -is [DateTimeOffset]) { return $Value.UtcDateTime }
  if ($Value -is [DateTime]) {
    $dateValue = [DateTime]$Value
    if ($dateValue.Kind -eq [DateTimeKind]::Unspecified) {
      return [DateTime]::SpecifyKind($dateValue, [DateTimeKind]::Utc)
    }
    return $dateValue.ToUniversalTime()
  }
  $parsed = [DateTime]::MinValue
  $styles = [System.Globalization.DateTimeStyles]::RoundtripKind
  $culture = [System.Globalization.CultureInfo]::InvariantCulture
  if ([DateTime]::TryParse([string]$Value, $culture, $styles, [ref]$parsed)) {
    if ($parsed.Kind -eq [DateTimeKind]::Unspecified) {
      return [DateTime]::SpecifyKind($parsed, [DateTimeKind]::Utc)
    }
    return $parsed.ToUniversalTime()
  }
  return $null
}

function Test-PowerSettingsAccessDeniedException {
  param([AllowNull()][object]$Exception)
  $cur = $Exception
  while ($null -ne $cur) {
    if ($cur -is [System.ComponentModel.Win32Exception] -or $cur -is [System.UnauthorizedAccessException]) {
      return $true
    }
    $cur = $cur.InnerException
  }
  return $false
}

function Test-PowerSettingsWorkerAlive {
  param(
    [AllowNull()][object]$State,
    [double]$HeartbeatTimeoutSeconds = 30,
    [DateTime]$NowUtc = [DateTime]::UtcNow
  )
  if ($null -eq $State) { return $false }
  $pidRaw = Get-PowerSettingsPropertyValue -Object $State -Name 'WorkerPid'
  $instanceRaw = Get-PowerSettingsPropertyValue -Object $State -Name 'WorkerInstanceId'
  $startRaw = Get-PowerSettingsPropertyValue -Object $State -Name 'WorkerStartTimeUtc'
  $heartbeatRaw = Get-PowerSettingsPropertyValue -Object $State -Name 'HeartbeatUtc'
  if ($null -eq $pidRaw -or $null -eq $heartbeatRaw) { return $false }
  if ([string]::IsNullOrWhiteSpace([string]$instanceRaw) -or [string]::IsNullOrWhiteSpace([string]$startRaw)) { return $false }
  $workerPid = 0
  if (-not [int]::TryParse([string]$pidRaw, [ref]$workerPid) -or $workerPid -le 0) { return $false }
  $recordedStart = ConvertTo-PowerSettingsUtcDateTime -Value $startRaw
  if ($null -eq $recordedStart) { return $false }
  $heartbeat = ConvertTo-PowerSettingsUtcDateTime -Value $heartbeatRaw
  if ($null -eq $heartbeat) { return $false }
  $ageSeconds = ($NowUtc.ToUniversalTime() - $heartbeat).TotalSeconds
  if ($ageSeconds -lt -5 -or $ageSeconds -gt $HeartbeatTimeoutSeconds) { return $false }
  $process = Get-Process -Id $workerPid -ErrorAction SilentlyContinue
  if ($null -eq $process -or [string]$process.ProcessName -notin @('powershell', 'pwsh')) { return $false }
  try {
    $rawStart = if ($null -ne $process.PSObject.Methods['get_StartTime']) { $process.get_StartTime() } else { $process.StartTime }
    $actualStart = ([DateTime]$rawStart).ToUniversalTime()
    if ([math]::Abs(($actualStart - $recordedStart).TotalSeconds) -gt 2.0) { return $false }
  }
  catch {
    # 普通权限进程读取提权 worker 的 StartTime 会触发 Access Denied（Win32Exception / UnauthorizedAccessException）；
    # 在身份字段完整、心跳新鲜且 PID 属于 PowerShell 进程时，按跨权限存活放行，避免误判“未运行”。
    if (-not (Test-PowerSettingsAccessDeniedException -Exception $_.Exception)) { return $false }
  }
  return $true
}

function Request-PowerSavingWorkerStop {
  # 只对确认存活的后台 worker 写停止请求，避免残留请求让下次启动立即退出。
  param(
    [string]$StatePath,
    [string]$StopPath,
    [DateTime]$NowUtc = [DateTime]::UtcNow
  )
  if ([string]::IsNullOrWhiteSpace($StatePath) -or [string]::IsNullOrWhiteSpace($StopPath)) { return $false }
  $state = $null
  try {
    $stateText = Read-SharedTextFile -Path $StatePath
    if ($null -eq $stateText) { return $false }
    $state = $stateText | ConvertFrom-Json
  }
  catch {
    return $false
  }
  if ($null -eq $state) { return $false }
  $alive = Test-PowerSettingsWorkerAlive -State $state -NowUtc $NowUtc
  if (-not $alive) {
    # 兼容启动时间无法校验但身份字段完整、心跳在 30 秒内且 PID 仍是 PowerShell 进程的场景。
    $heartbeatRaw = Get-PowerSettingsPropertyValue -Object $state -Name 'HeartbeatUtc'
    $instanceRaw = Get-PowerSettingsPropertyValue -Object $state -Name 'WorkerInstanceId'
    $startRaw = Get-PowerSettingsPropertyValue -Object $state -Name 'WorkerStartTimeUtc'
    $heartbeat = ConvertTo-PowerSettingsUtcDateTime -Value $heartbeatRaw
    if ($null -eq $heartbeat) { return $false }
    $ageSeconds = ($NowUtc.ToUniversalTime() - $heartbeat).TotalSeconds
    if ($ageSeconds -lt -5 -or $ageSeconds -gt 30) { return $false }
    if ([string]::IsNullOrWhiteSpace([string]$instanceRaw) -or [string]::IsNullOrWhiteSpace([string]$startRaw)) { return $false }
    $workerPid = 0
    $pidRaw = Get-PowerSettingsPropertyValue -Object $state -Name 'WorkerPid'
    if (-not [int]::TryParse([string]$pidRaw, [ref]$workerPid) -or $workerPid -le 0) { return $false }
    $process = Get-Process -Id $workerPid -ErrorAction SilentlyContinue
    if ($null -eq $process -or [string]$process.ProcessName -notin @('powershell', 'pwsh')) { return $false }
  }
  Write-AtomicTextFile -Path $StopPath -Content 'stop'
  return $true
}

function Format-PowerSettingsApplyErrorReason {
  param([string]$Reason)
  $text = if ([string]::IsNullOrWhiteSpace($Reason)) { '配置无效' } else { $Reason.Trim() }
  $readPrefix = '功耗设置读取失败，继续使用上次有效设置：'
  if ($text.StartsWith($readPrefix, [System.StringComparison]::Ordinal)) {
    $text = $text.Substring($readPrefix.Length)
  }
  elseif ($text.StartsWith('功耗设置文件不存在，继续使用当前有效设置', [System.StringComparison]::Ordinal)) {
    $text = '功耗设置文件不存在'
  }
  $text = $text.Trim().TrimEnd('。')
  if ([string]::IsNullOrWhiteSpace($text)) { return '配置无效' }
  return $text
}

function Get-PowerSettingsReceiptStatus {
  param(
    [Parameter(Mandatory = $true)][object]$Settings,
    [AllowNull()][object]$State,
    [bool]$StateExists = $false,
    [bool]$WorkerAlive = $false,
    [double]$WaitSeconds = 0,
    [double]$TimeoutSeconds = 15
  )
  if (-not [bool]$Settings.Success) {
    # 首次运行尚未生成配置文件属于正常状态，不应显示为“应用失败”。
    $fileExistsValue = Get-PowerSettingsPropertyValue -Object $Settings -Name 'FileExists'
    if ($null -ne $fileExistsValue -and -not [bool]$fileExistsValue) {
      return [pscustomobject]@{
        Status = 'Default'
        Text = '尚未保存自定义设置，当前使用默认值，保存后生效'
      }
    }
    $reason = [string]$Settings.ErrorMessage
    if ([string]::IsNullOrWhiteSpace($reason)) { $reason = '配置无效' }
    if ($WorkerAlive -and $StateExists -and $null -ne $State) {
      $stateError = [string](Get-PowerSettingsPropertyValue -Object $State -Name 'ConfigApplyError')
      if (-not [string]::IsNullOrWhiteSpace($stateError)) { $reason = $stateError }
    }
    $reason = Format-PowerSettingsApplyErrorReason -Reason $reason
    return [pscustomobject]@{
      Status = 'ApplyFailed'
      Text = ('应用失败：{0}。后台继续使用上次有效设置。' -f $reason)
    }
  }
  if (-not $StateExists -or $null -eq $State -or -not $WorkerAlive) {
    return [pscustomobject]@{
      Status = 'Idle'
      Text = '已保存，省电未运行，下次开启时生效'
    }
  }
  if (-not (Test-PowerSettingsHasReceipt -State $State)) {
    return [pscustomobject]@{
      Status = 'UnknownLegacy'
      Text = '后台版本较旧，无法确认应用状态，请执行一次 -Off 后再 -On'
    }
  }
  $errorText = [string](Get-PowerSettingsPropertyValue -Object $State -Name 'ConfigApplyError')
  $errorRevisionRaw = Get-PowerSettingsPropertyValue -Object $State -Name 'ConfigApplyErrorRevision'
  $errorRevision = 0
  if ($null -ne $errorRevisionRaw) {
    [void][int]::TryParse([string]$errorRevisionRaw, [ref]$errorRevision)
  }
  if (-not [string]::IsNullOrWhiteSpace($errorText) -and $errorRevision -eq [int]$Settings.Revision) {
    $errorReason = Format-PowerSettingsApplyErrorReason -Reason $errorText
    return [pscustomobject]@{
      Status = 'ApplyFailed'
      Text = ('应用失败：{0}。后台继续使用上次有效设置。' -f $errorReason)
    }
  }
  if (Test-PowerSettingsReceiptMatches -Settings $Settings -State $State) {
    return [pscustomobject]@{
      Status = 'Applied'
      Text = ('已生效（后台已采用，修订 {0}）' -f [int]$Settings.Revision)
    }
  }
  if ($WaitSeconds -ge $TimeoutSeconds) {
    return [pscustomobject]@{
      Status = 'Timeout'
      Text = '等待后台应用（设置已保存，可稍后重新打开查看）'
    }
  }
  return [pscustomobject]@{
    Status = 'Waiting'
    Text = ('已保存，等待后台应用…（修订 {0}）' -f [int]$Settings.Revision)
  }
}