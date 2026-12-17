# 功耗配置校验.ps1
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