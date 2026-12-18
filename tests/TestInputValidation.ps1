# 测试输入校验.ps1
# 只读测试：验证共享瓦数校验规则，以及 worker 读取配置时的回退与恢复行为。
# 使用临时目录和临时配置，不修改正式配置、日志或电源状态。

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $projectRoot 'SettingsValidation.ps1')

function Assert-True {
  param([bool]$Condition, [string]$Message)
  if (-not $Condition) { throw $Message }
}

function Assert-Equal {
  param([object]$Actual, [object]$Expected, [string]$Message)
  if ([string]$Actual -ne [string]$Expected) {
    throw ("{0} 实际=[{1}] 期望=[{2}]" -f $Message, $Actual, $Expected)
  }
}

# 1. 共享校验函数
$validCases = @(
  @{ Text = '5'; Expected = 5.0 },
  @{ Text = '12'; Expected = 12.0 },
  @{ Text = '18'; Expected = 18.0 },
  @{ Text = '19.5'; Expected = 19.5 },
  @{ Text = '24'; Expected = 24.0 },
  @{ Text = '100'; Expected = 100.0 },
  @{ Text = '019.5'; Expected = 19.5 },
  @{ Text = ' 19.5 '; Expected = 19.5 }
)
foreach ($case in $validCases) {
  $parsed = 0.0
  $reason = ''
  Assert-True (ConvertTo-ValidWatts -Text $case.Text -Value ([ref]$parsed) -Reason ([ref]$reason)) "合法输入 [$($case.Text)] 被拒绝：$reason"
  Assert-True ([math]::Abs($parsed - [double]$case.Expected) -lt 1e-9) "合法输入 [$($case.Text)] 解析值不正确"
}

$invalidCases = @('1e2', '1,5', '0.001', '24.999', '12.', '.5', '+5', '-1', '4.9', '100.1', '１２', '', '1 5', '19.55', 'abc', '1.2.3')
foreach ($text in $invalidCases) {
  $parsed = 0.0
  $reason = ''
  Assert-True (-not (ConvertTo-ValidWatts -Text $text -Value ([ref]$parsed) -Reason ([ref]$reason))) "非法输入 [$text] 被错误接受"
  Assert-True (-not [string]::IsNullOrWhiteSpace($reason)) "非法输入 [$text] 未返回原因"
}

$valueValid = @(5.0, 12.0, 18.0, 19.5, 24.0, 100.0)
foreach ($v in $valueValid) {
  $reason = ''
  Assert-True (Test-ValidWattsValue -Value $v -Reason ([ref]$reason)) "合法数值 [$v] 被拒绝：$reason"
}
$valueInvalid = @(0.0, 4.9, 12.34, 100.1, 1000.0)
foreach ($v in $valueInvalid) {
  $reason = ''
  Assert-True (-not (Test-ValidWattsValue -Value $v -Reason ([ref]$reason))) "非法数值 [$v] 被错误接受"
}
Assert-Equal (Format-Watts 19.5) '19.5' 'Format-Watts 19.5 格式错误'
Assert-Equal (Format-Watts 18) '18' 'Format-Watts 18 格式错误'

# 2. worker 配置读取行为（临时文件）
$tempDir = Join-Path $env:TEMP ('省电输入校验测试_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
$originalLocation = Get-Location
try {
  Set-Location -LiteralPath $projectRoot
  $env:POWER_SAVING_PLAN_DATA_ROOT = $tempDir
  $null = . (Join-Path $projectRoot 'PowerSavingWorker.ps1')

  $SettingsPath = Join-Path $tempDir 'settings.json'
  $LogDir = Join-Path $tempDir 'logs'
  $LogPath = Join-Path $LogDir 'power-saving.log'
  $OldLogPath = Join-Path $LogDir 'power-saving.old.log'
  New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
  $script:LastValidControlSettings = $null
  $script:LastSettingsError = ''

  function Write-TestSettings {
    param([string]$Content)
    Set-Content -LiteralPath $SettingsPath -Value $Content -Encoding UTF8
  }
  function Get-TestLogLineCount {
    if (-not (Test-Path -LiteralPath $LogPath)) { return 0 }
    return @(Get-Content -LiteralPath $LogPath -ErrorAction SilentlyContinue).Count
  }

  # 2.1 文件缺失：默认 18 W，只记录一次日志
  $settings = Read-ControlSettings
  Assert-Equal $settings.MaximumTargetWatts '18' '缺失配置时瓦数回退错误'
  Assert-Equal $settings.AutoAdjust 'True' '缺失配置时自动调节默认值错误'
  $logCount = Get-TestLogLineCount
  $settings = Read-ControlSettings
  Assert-Equal (Get-TestLogLineCount) $logCount '缺失配置日志重复写入'

  # 2.2 合法配置：19.5 W、关闭自动调节
  Write-TestSettings '{"MaximumTargetWatts":19.5,"AutoAdjust":false,"IsCustom":true,"UpdatedAt":"2026-12-17T00:00:00+08:00"}'
  $settings = Read-ControlSettings
  Assert-Equal $settings.MaximumTargetWatts '19.5' '合法配置 19.5 未被采用'
  Assert-Equal $settings.AutoAdjust 'False' '合法配置 AutoAdjust 未被采用'

  # 2.3 非法配置：0.001、超范围、损坏 JSON 均保留上次有效值，且同类错误不重复刷日志
  Write-TestSettings '{"MaximumTargetWatts":0.001,"AutoAdjust":true,"IsCustom":true}'
  $settings = Read-ControlSettings
  Assert-Equal $settings.MaximumTargetWatts '19.5' '0.001 非法配置未保留上次有效值'
  $logCount = Get-TestLogLineCount
  $settings = Read-ControlSettings
  Assert-Equal $settings.MaximumTargetWatts '19.5' '重复读取非法配置时值变化'
  Assert-Equal (Get-TestLogLineCount) $logCount '重复非法配置日志刷屏'

  Write-TestSettings '{"MaximumTargetWatts":100.1,"AutoAdjust":true}'
  $settings = Read-ControlSettings
  Assert-Equal $settings.MaximumTargetWatts '19.5' '超范围配置未保留上次有效值'

  Write-TestSettings '{bad json'
  $settings = Read-ControlSettings
  Assert-Equal $settings.MaximumTargetWatts '19.5' '损坏 JSON 未保留上次有效值'

  Write-TestSettings '{"MaximumTargetWatts":12.5,"AutoAdjust":true,"IsCustom":true}'
  $settings = Read-ControlSettings
  Assert-Equal $settings.MaximumTargetWatts '12.5' '恢复合法配置 12.5 未被采用'
  Assert-Equal $settings.AutoAdjust 'True' '恢复合法配置 AutoAdjust 未被采用'

  # 2.4 运行过程中配置被删除：继续使用上次有效值
  Remove-Item -LiteralPath $SettingsPath -Force
  $settings = Read-ControlSettings
  Assert-Equal $settings.MaximumTargetWatts '12.5' '配置文件删除后未保留上次有效值'

  # 2.5 配置重新出现：继续采用新值
  Write-TestSettings '{"MaximumTargetWatts":24,"AutoAdjust":false,"IsCustom":false}'
  $settings = Read-ControlSettings
  Assert-Equal $settings.MaximumTargetWatts '24' '重新出现的合法配置未被采用'
  Assert-Equal $settings.AutoAdjust 'False' '重新出现的 AutoAdjust 未被采用'
}
finally {
  Set-Location -LiteralPath $originalLocation
  Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output '输入校验测试通过：共享规则正常，worker 非法配置会保留上次有效值，合法配置可恢复应用。'