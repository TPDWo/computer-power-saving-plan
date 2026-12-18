# 首启与运行态文案回归测试。
# 通过 PowerControlUi.ps1 -StatusProbe 在不创建窗口的前提下核对状态行文案。

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $projectRoot 'AtomicFileWrite.ps1')
. (Join-Path $projectRoot 'ProcessMutex.ps1')
. (Join-Path $projectRoot 'SettingsValidation.ps1')

$psPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$uiPath = Join-Path $projectRoot 'PowerControlUi.ps1'
$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ('PowerSavingPlanProbeTest_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
$script:failures = New-Object 'System.Collections.Generic.List[string]'
$script:assertCount = 0

function Assert-True {
  param([bool]$Condition, [string]$Message)
  $script:assertCount += 1
  if (-not $Condition) { $script:failures.Add($Message); Write-Output ('失败：' + $Message) }
  else { Write-Output ('通过：' + $Message) }
}

function Assert-Contains {
  param([string]$Text, [string]$Expected, [string]$Message)
  $script:assertCount += 1
  if ($Text -notlike ('*' + $Expected + '*')) { $script:failures.Add($Message + ' 实际=[' + $Text + ']'); Write-Output ('失败：' + $Message) }
  else { Write-Output ('通过：' + $Message) }
}

function Invoke-StatusProbe {
  $env:POWER_SAVING_PLAN_DATA_ROOT = $tempDir
  try {
    $output = & $psPath -NoProfile -ExecutionPolicy Bypass -File $uiPath -StatusProbe 2>&1
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output -join "`n") }
  }
  finally {
    Remove-Item Env:\POWER_SAVING_PLAN_DATA_ROOT -ErrorAction SilentlyContinue
  }
}

try {
  $first = Invoke-StatusProbe
  Assert-True ($first.ExitCode -eq 0) '首启探测应正常退出'
  Assert-Contains $first.Output 'STATUS=Default' '缺少配置文件时应判定为默认值状态'
  Assert-Contains $first.Output '尚未保存自定义设置' '首启文案应说明使用默认值'
  Assert-True ($first.Output -notlike '*应用失败*') '首启不应出现应用失败提示'
  Assert-True (@(Get-ChildItem -LiteralPath $tempDir -Recurse -File -ErrorAction SilentlyContinue).Count -eq 0) '状态探测不应写入任何数据文件'

  $null = Save-PowerSettingsFile -Path (Join-Path $tempDir 'settings.json') -MaximumTargetWatts 19.5 -AutoAdjust $true -IsCustom $false
  $second = Invoke-StatusProbe
  Assert-True ($second.ExitCode -eq 0) '有配置探测应正常退出'
  Assert-Contains $second.Output 'SETTINGS_EXISTS=True' '应识别到已保存的配置'
  Assert-Contains $second.Output 'STATUS=Idle' '后台未运行时应判定为 Idle'
  Assert-Contains $second.Output '省电未运行' '后台未运行时文案应提示省电未运行'
}
finally {
  Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failures.Count -gt 0) {
  throw ('状态探针测试失败：' + ($script:failures -join '；'))
}
Write-Output ('状态探针测试通过：{0} 项断言。' -f $script:assertCount)