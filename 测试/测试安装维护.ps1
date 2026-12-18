# 测试安装维护.ps1
# 在临时项目副本、临时快捷方式目录和测试用 HKCU 键中验证安装、重复修复、迁移路径、
# 归属保护、运行中拒绝卸载和幂等卸载；不触碰正式快捷方式、正式协议、正式配置和电源方案。

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $projectRoot '安装维护.ps1')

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

function Assert-Throws {
  param([scriptblock]$Action, [string]$Message)
  $thrown = $false
  try { & $Action } catch { $thrown = $true }
  if (-not $thrown) {
    $script:testFailures.Add($Message)
    Write-Output ('失败：' + $Message)
  }
  else {
    Write-Output ('通过：' + $Message)
  }
}

function Copy-TestProject {
  param([string]$Source, [string]$Destination)
  New-Item -ItemType Directory -Path $Destination -Force | Out-Null
  $files = @('调整功耗.ps1', '电池省电计划.ps1', '打开功耗调节.vbs', '启动功耗托盘.vbs', '界面启动.ps1', '功耗图标.ico')
  foreach ($name in $files) {
    Copy-Item -LiteralPath (Join-Path $Source $name) -Destination (Join-Path $Destination $name) -Force
  }
}

function Assert-ShortcutSpec {
  param([string]$Path, [string]$ExpectedRoot, [string]$MessagePrefix)
  Assert-True (Test-Path -LiteralPath $Path) ($MessagePrefix + '快捷方式存在')
  if (-not (Test-Path -LiteralPath $Path)) { return }
  $shell = New-Object -ComObject WScript.Shell
  $shortcut = $shell.CreateShortcut($Path)
  Assert-Equal ([string]$shortcut.TargetPath) (Get-PowerSavingWScriptPath) ($MessagePrefix + '目标为 wscript.exe')
  Assert-Equal ([string]$shortcut.Arguments) ('"' + (Join-Path $ExpectedRoot '打开功耗调节.vbs') + '"') ($MessagePrefix + '参数指向当前项目 VBS')
  Assert-Equal ([string]$shortcut.WorkingDirectory) $ExpectedRoot ($MessagePrefix + '工作目录为当前项目')
  Assert-Equal ([string]$shortcut.IconLocation) ((Join-Path $ExpectedRoot '功耗图标.ico') + ',0') ($MessagePrefix + '图标为当前项目图标')
  Assert-Equal ([string]$shortcut.Description) '打开电池省电计划功耗调节窗口' ($MessagePrefix + '描述正确')
}

$tempRoot = Join-Path $env:TEMP ('电脑省电计划 安装测试 ' + [guid]::NewGuid().ToString('N'))
$rootOne = Join-Path $tempRoot '原路径 副本一'
$rootTwo = Join-Path $tempRoot '新路径 副本二'
$startMenuDir = Join-Path $tempRoot 'StartMenu'
$desktopDir = Join-Path $tempRoot 'Desktop'
$testRegistry = 'HKCU:\Software\Classes\doubao-battery-saver-test-' + [guid]::NewGuid().ToString('N')

try {
  New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
  Copy-TestProject -Source $projectRoot -Destination $rootOne
  Copy-TestProject -Source $projectRoot -Destination $rootTwo
  $configMarkerOne = Join-Path $rootOne '功耗设置.json'
  $configMarkerTwo = Join-Path $rootTwo '功耗设置.json'
  Set-Content -LiteralPath $configMarkerOne -Value '{"MaximumTargetWatts":18,"AutoAdjust":true,"IsCustom":false}' -Encoding UTF8
  Set-Content -LiteralPath $configMarkerTwo -Value '{"MaximumTargetWatts":18,"AutoAdjust":true,"IsCustom":false}' -Encoding UTF8

  $expectedLauncherOne = Join-Path $rootOne '打开功耗调节.vbs'
  $expectedLauncherTwo = Join-Path $rootTwo '打开功耗调节.vbs'
  $wscript = Get-PowerSavingWScriptPath
  $expectedCommandOne = '"' + $wscript + '" "' + $expectedLauncherOne + '" "%1"'
  $expectedCommandTwo = '"' + $wscript + '" "' + $expectedLauncherTwo + '" "%1"'

  # 1. 首次安装：项目内快捷方式和开始菜单快捷方式，不默认创建桌面快捷方式
  $result1 = Invoke-PowerSavingIntegration -Mode 'Install' -ProjectRoot $rootOne -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry
  Assert-Equal $result1.Mode 'Install' '首次安装模式正确'
  Assert-Equal $result1.Shortcuts.Count 2 '默认只创建项目内和开始菜单快捷方式'
  Assert-Equal $result1.Shortcuts[0].Action 'Created' '项目内快捷方式标记为已创建'
  Assert-Equal $result1.Shortcuts[1].Action 'Created' '开始菜单快捷方式标记为已创建'
  Assert-Equal $result1.Protocol.Action 'Created' '协议首次注册标记为已创建'
  Assert-True (-not (Test-Path -LiteralPath (Join-Path $desktopDir '电脑省电计划.lnk'))) '默认不创建桌面快捷方式'
  Assert-ShortcutSpec -Path (Join-Path $rootOne '调整功耗.lnk') -ExpectedRoot $rootOne -MessagePrefix '首次安装项目内'
  Assert-ShortcutSpec -Path (Join-Path $startMenuDir '电脑省电计划.lnk') -ExpectedRoot $rootOne -MessagePrefix '首次安装开始菜单'

  $protocol1 = Get-PowerSavingProtocolSnapshot -RegistryPath $testRegistry
  Assert-True $protocol1.Exists '测试协议键已创建'
  Assert-Equal $protocol1.Description 'URL:电池省电计划功耗调节' '协议默认说明正确'
  Assert-True $protocol1.UrlProtocolExists 'URL Protocol 空值存在'
  Assert-Equal $protocol1.UrlProtocolValue '' 'URL Protocol 值为空字符串'
  Assert-Equal $protocol1.DefaultIcon ('"' + (Join-Path $rootOne '功耗图标.ico') + '"') '协议默认图标指向当前项目'
  Assert-Equal $protocol1.Command $expectedCommandOne '协议打开命令指向当前项目 VBS'

  # 2. 重复安装保持幂等
  $resultRepeat = Invoke-PowerSavingIntegration -Mode 'Repair' -ProjectRoot $rootOne -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry
  Assert-Equal $resultRepeat.Shortcuts[0].Action 'Unchanged' '重复修复时项目内快捷方式保持不变'
  Assert-Equal $resultRepeat.Shortcuts[1].Action 'Unchanged' '重复修复时开始菜单快捷方式保持不变'
  Assert-Equal $resultRepeat.Protocol.Action 'Unchanged' '重复修复时协议保持不变'

  # 3. Repair -DesktopShortcut 补建桌面快捷方式
  $resultDesktop = Invoke-PowerSavingIntegration -Mode 'Repair' -ProjectRoot $rootOne -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry -DesktopShortcut
  Assert-Equal $resultDesktop.Shortcuts.Count 3 '启用 -DesktopShortcut 后创建桌面快捷方式'
  Assert-Equal $resultDesktop.Shortcuts[2].Action 'Created' '桌面快捷方式标记为已创建'
  Assert-ShortcutSpec -Path (Join-Path $desktopDir '电脑省电计划.lnk') -ExpectedRoot $rootOne -MessagePrefix '桌面快捷方式'

  # 4. 复制到新路径后运行修复：连旧快捷方式一起复制过来，修复后全部改指向副本二
  Copy-Item -LiteralPath (Join-Path $rootOne '调整功耗.lnk') -Destination (Join-Path $rootTwo '调整功耗.lnk') -Force
  $resultMove = Invoke-PowerSavingIntegration -Mode 'Repair' -ProjectRoot $rootTwo -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry -DesktopShortcut
  Assert-Equal $resultMove.Shortcuts[0].Action 'Updated' '副本二项目内快捷方式由旧路径更新为新路径'
  Assert-Equal $resultMove.Shortcuts[0].PreviousArguments ('"' + $expectedLauncherOne + '"') '副本二项目内快捷方式记录原指向'
  Assert-Equal $resultMove.Shortcuts[1].Action 'Updated' '开始菜单快捷方式已迁移到副本二'
  Assert-Equal $resultMove.Shortcuts[2].Action 'Updated' '桌面快捷方式已迁移到副本二'
  Assert-Equal $resultMove.Protocol.Action 'Updated' '协议已迁移到副本二'
  Assert-Equal $resultMove.Protocol.PreviousCommand $expectedCommandOne '协议迁移结果记录原指向'
  Assert-ShortcutSpec -Path (Join-Path $rootTwo '调整功耗.lnk') -ExpectedRoot $rootTwo -MessagePrefix '迁移后副本二项目内'
  Assert-ShortcutSpec -Path (Join-Path $startMenuDir '电脑省电计划.lnk') -ExpectedRoot $rootTwo -MessagePrefix '迁移后开始菜单'
  Assert-ShortcutSpec -Path (Join-Path $desktopDir '电脑省电计划.lnk') -ExpectedRoot $rootTwo -MessagePrefix '迁移后桌面'
  $protocol2 = Get-PowerSavingProtocolSnapshot -RegistryPath $testRegistry
  Assert-Equal $protocol2.Command $expectedCommandTwo '协议命令已指向副本二'

  # 5. 从旧副本卸载：不删除副本二的快捷方式与协议，只删旧副本自己的项目快捷方式
  $resultOldUninstall = Invoke-PowerSavingUninstall -ProjectRoot $rootOne -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry
  Assert-Equal $resultOldUninstall.Shortcuts[0].Action 'Removed' '旧副本项目内快捷方式已删除'
  Assert-Equal $resultOldUninstall.Shortcuts[1].Action 'RetainedOtherOwner' '旧副本卸载保留已被副本二接管的开始菜单快捷方式'
  Assert-Equal $resultOldUninstall.Shortcuts[2].Action 'RetainedOtherOwner' '旧副本卸载保留已被副本二接管的桌面快捷方式'
  Assert-Equal $resultOldUninstall.Protocol.Action 'RetainedOtherOwner' '旧副本卸载保留已被副本二接管的协议'
  Assert-True (Test-Path -LiteralPath (Join-Path $startMenuDir '电脑省电计划.lnk')) '副本二的开始菜单快捷方式仍在'
  Assert-True (Test-Path -LiteralPath $configMarkerOne) '卸载不删除用户配置文件'

  # 6. 有运行状态或待恢复事务时拒绝卸载且不修改任何注册
  $statePathTwo = Join-Path $rootTwo '运行状态.json'
  Set-Content -LiteralPath $statePathTwo -Value '{}' -Encoding UTF8
  Assert-Throws { Invoke-PowerSavingUninstall -ProjectRoot $rootTwo -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry } '存在运行状态时拒绝卸载'
  Assert-True (Test-Path -LiteralPath (Join-Path $startMenuDir '电脑省电计划.lnk')) '拒绝卸载时开始菜单快捷方式未变'
  Assert-True (Test-Path -LiteralPath $testRegistry) '拒绝卸载时协议注册未变'
  Remove-Item -LiteralPath $statePathTwo -Force

  $transactionPathTwo = Join-Path $rootTwo '电源方案事务.json'
  Set-Content -LiteralPath $transactionPathTwo -Value '{}' -Encoding UTF8
  Assert-Throws { Invoke-PowerSavingUninstall -ProjectRoot $rootTwo -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry } '存在待恢复事务时拒绝卸载'
  Assert-True (Test-Path -LiteralPath $testRegistry) '存在待恢复事务时协议注册未变'
  Remove-Item -LiteralPath $transactionPathTwo -Force

  # 7. 当前归属副本卸载：清理全部本副本快捷方式与协议，保留源码和配置
  $resultFinalUninstall = Invoke-PowerSavingUninstall -ProjectRoot $rootTwo -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry
  Assert-Equal $resultFinalUninstall.Shortcuts[0].Action 'Removed' '副本二项目内快捷方式已删除'
  Assert-Equal $resultFinalUninstall.Shortcuts[1].Action 'Removed' '副本二开始菜单快捷方式已删除'
  Assert-Equal $resultFinalUninstall.Shortcuts[2].Action 'Removed' '副本二桌面快捷方式已删除'
  Assert-Equal $resultFinalUninstall.Protocol.Action 'Removed' '副本二协议注册已删除'
  Assert-True (-not (Test-Path -LiteralPath (Join-Path $startMenuDir '电脑省电计划.lnk'))) '开始菜单快捷方式文件已不存在'
  Assert-True (-not (Test-Path -LiteralPath $testRegistry)) '协议注册表键已不存在'
  Assert-True (Test-Path -LiteralPath $configMarkerTwo) '卸载保留配置文件'
  Assert-True (Test-Path -LiteralPath (Join-Path $rootTwo '调整功耗.ps1')) '卸载保留源码'

  # 8. 重复卸载幂等
  $resultReuninstall = Invoke-PowerSavingUninstall -ProjectRoot $rootTwo -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry
  Assert-Equal $resultReuninstall.Shortcuts[0].Action 'Missing' '重复卸载项目内快捷方式视为已不存在'
  Assert-Equal $resultReuninstall.Shortcuts[1].Action 'Missing' '重复卸载开始菜单快捷方式视为已不存在'
  Assert-Equal $resultReuninstall.Protocol.Action 'Missing' '重复卸载协议视为已不存在'

  # 9. 项目文件不完整时拒绝安装且不写入协议
  $brokenRoot = Join-Path $tempRoot '缺文件副本'
  New-Item -ItemType Directory -Path $brokenRoot -Force | Out-Null
  Copy-Item -LiteralPath (Join-Path $rootOne '调整功耗.ps1') -Destination (Join-Path $brokenRoot '调整功耗.ps1') -Force
  $brokenRegistry = 'HKCU:\Software\Classes\doubao-battery-saver-test-' + [guid]::NewGuid().ToString('N')
  try {
    Assert-Throws { Invoke-PowerSavingIntegration -Mode 'Install' -ProjectRoot $brokenRoot -StartMenuDirectory (Join-Path $tempRoot 'BadStartMenu') -DesktopDirectory (Join-Path $tempRoot 'BadDesktop') -ProtocolRegistryPath $brokenRegistry } '缺少项目文件时拒绝安装'
    Assert-True (-not (Test-Path -LiteralPath $brokenRegistry)) '缺少项目文件时不创建协议注册'
  }
  finally {
    if (Test-Path -LiteralPath $brokenRegistry) { Remove-Item -LiteralPath $brokenRegistry -Recurse -Force }
  }
}
finally {
  if (Test-Path -LiteralPath $testRegistry) { Remove-Item -LiteralPath $testRegistry -Recurse -Force -ErrorAction SilentlyContinue }
  if (Test-Path -LiteralPath $tempRoot) { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Output ('完成，共 ' + $script:testFailures.Count + ' 项失败。')
if ($script:testFailures.Count -gt 0) { exit 1 }
