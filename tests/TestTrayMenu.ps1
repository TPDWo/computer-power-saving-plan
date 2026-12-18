# TestTrayMenu.ps1
# 构造真实托盘右键菜单（不显示图标），校验标题、入口、最小宽度和自定义渲染器。

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $projectRoot 'PowerControlUi.ps1'
$powerShellPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"

$script:testFailures = New-Object 'System.Collections.Generic.List[string]'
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

$tempDir = Join-Path $env:TEMP ('PowerSavingPlanTrayMenuTest_' + [guid]::NewGuid().ToString('N'))
$oldDataRoot = $env:POWER_SAVING_PLAN_DATA_ROOT
try {
  New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
  $env:POWER_SAVING_PLAN_DATA_ROOT = $tempDir
  $output = & $powerShellPath -STA -NoProfile -ExecutionPolicy Bypass -File $scriptPath -TrayHost -TrayMenuProbe 2>&1
  $exitCode = $LASTEXITCODE
  $text = ($output | Out-String)
  Assert-True ($exitCode -eq 0) ('托盘菜单探针退出码为 0，实际 ' + $exitCode)
  Assert-True ($text.Contains('TRAY_MENU_ITEMS=PowerSavingPlan||调整功耗||关闭程序')) '菜单包含标题、调整功耗和关闭程序'
  Assert-True ($text.Contains('TRAY_MENU_MIN_WIDTH=198')) '菜单最小宽度为 198'
  Assert-True ($text.Contains('TRAY_MENU_RENDERER=PspTrayRenderer')) '菜单使用自定义渲染器'
  Assert-True ($text.Contains('TRAY_MENU_EXIT_COUNT=1')) '关闭程序入口唯一'
  Assert-True (-not [System.IO.File]::Exists((Join-Path $tempDir 'ui-host.ready'))) '菜单探针不写托盘就绪标记'
  Assert-True (-not [System.IO.File]::Exists((Join-Path $tempDir 'state.json'))) '菜单探针不写运行状态'
}
finally {
  if ($null -eq $oldDataRoot) { Remove-Item Env:POWER_SAVING_PLAN_DATA_ROOT -ErrorAction SilentlyContinue }
  else { $env:POWER_SAVING_PLAN_DATA_ROOT = $oldDataRoot }
  Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:testFailures.Count -gt 0) {
  Write-Output ('失败：' + $script:testFailures.Count + ' 项')
  exit 1
}
Write-Output '全部托盘菜单测试通过。'
exit 0