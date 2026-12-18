# TestTrayMenu.ps1
# 构造真实托盘右键菜单（不显示图标），校验只有两个操作项和统一渲染器。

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
  Assert-True ($text.Contains('TRAY_MENU_ITEMS=调整功耗|关闭程序')) '菜单只有调整功耗和关闭程序'
  Assert-True ($text.Contains('TRAY_MENU_MIN_WIDTH=0')) '菜单不设固定最小宽度，按文字尺寸决定'
  Assert-True ($text.Contains('TRAY_MENU_RENDERER=PspTrayRenderer')) '菜单使用统一渲染器'
  Assert-True ($text.Contains('TRAY_MENU_EXIT_COUNT=1')) '关闭程序入口唯一'
  $textSizeMatch = [regex]::Match($text, 'TRAY_MENU_TEXT_SIZE=(\d+)x(\d+)')
  $itemSizeMatch = [regex]::Match($text, 'TRAY_MENU_ITEM_SIZE=(\d+)x(\d+)')
  $exitSizeMatch = [regex]::Match($text, 'TRAY_MENU_EXIT_ITEM_SIZE=(\d+)x(\d+)')
  $menuSizeMatch = [regex]::Match($text, 'TRAY_MENU_SIZE=(\d+)x(\d+)')
  Assert-True ($textSizeMatch.Success -and $itemSizeMatch.Success -and $exitSizeMatch.Success -and $menuSizeMatch.Success) '探针输出文字尺寸、两个菜单项尺寸和菜单整体尺寸'
  if ($textSizeMatch.Success -and $itemSizeMatch.Success -and $exitSizeMatch.Success -and $menuSizeMatch.Success) {
    $textWidth = [int]$textSizeMatch.Groups[1].Value
    $textHeight = [int]$textSizeMatch.Groups[2].Value
    $itemWidth = [int]$itemSizeMatch.Groups[1].Value
    $itemHeight = [int]$itemSizeMatch.Groups[2].Value
    $exitWidth = [int]$exitSizeMatch.Groups[1].Value
    $exitHeight = [int]$exitSizeMatch.Groups[2].Value
    $menuWidth = [int]$menuSizeMatch.Groups[1].Value
    $menuHeight = [int]$menuSizeMatch.Groups[2].Value
    Assert-True ($itemWidth -eq $exitWidth -and $itemHeight -eq $exitHeight) '两个菜单项尺寸一致'
    Assert-True (($itemWidth - $textWidth) -eq 18) ('菜单项水平留白按字形尺寸对称补偿（宽度差 18，实际 ' + ($itemWidth - $textWidth) + '）')
    Assert-True (($itemHeight - $textHeight) -eq 21) ('菜单项垂直留白按字形尺寸对称补偿（高度差 21，实际 ' + ($itemHeight - $textHeight) + '）')
    Assert-True ($menuWidth -eq $itemWidth) ('菜单整体宽度等于菜单项宽度，不额外留出左侧空白（实际 ' + $menuWidth + '，菜单项 ' + $itemWidth + '）')
    Assert-True ($menuHeight -eq ($itemHeight * 2 + 4)) ('菜单整体高度等于两个菜单项加系统默认上下各 2px（实际 ' + $menuHeight + '，期望 ' + ($itemHeight * 2 + 4) + '）')
  }
  $uiSource = [System.IO.File]::ReadAllText($scriptPath, [System.Text.Encoding]::UTF8)
  Assert-True ($uiSource.Contains('TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter')) '菜单项文字水平、垂直居中绘制'
  Assert-True ($uiSource.Contains('$script:HostTrayMenu.AutoSize = $false')) '关闭菜单自动尺寸，避免默认 128 最小宽度破坏对称'
  Assert-True ($uiSource.Contains('$script:HostTrayMenu.Size = New-Object System.Drawing.Size($trayMenuItemWidth, $trayMenuHeight)')) '菜单整体尺寸按菜单项宽度与高度固定'
  Assert-True (-not $uiSource.Contains('$script:HostTrayMenu.Padding = New-Object System.Windows.Forms.Padding(4, 4, 4, 4)')) '不再设置会被 ContextMenuStrip 忽略并重置的 Padding 属性'
  Assert-True (-not $uiSource.Contains('hostMenuItem.Padding = New-Object System.Windows.Forms.Padding(12, 7, 12, 7)')) '不再使用会破坏等距的旧内边距'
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