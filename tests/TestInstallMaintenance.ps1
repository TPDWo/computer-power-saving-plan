# TestInstallMaintenance.ps1
# 在临时项目副本、临时快捷方式目录、临时数据目录和测试用 HKCU 键中验证安装、重复修复、迁移路径、
# exe 优先启动、零注册表便携边界、归属保护、运行中拒绝卸载和幂等卸载；不触碰正式快捷方式、正式协议、正式配置和电源方案。

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $projectRoot 'InstallMaintenance.ps1')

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
  $files = @('PathConfig.ps1', 'PowerControlUi.ps1', 'PowerSavingWorker.ps1', 'OpenPowerControl.vbs', 'StartPowerTray.vbs', 'UiLauncher.ps1', 'PowerSavingIcon.ico')
  foreach ($name in $files) {
    Copy-Item -LiteralPath (Join-Path $Source $name) -Destination (Join-Path $Destination $name) -Force
  }
}

function Assert-ShortcutSpec {
  param([string]$Path, [string]$ExpectedRoot, [bool]$UseExecutable, [string]$MessagePrefix)
  Assert-True (Test-Path -LiteralPath $Path) ($MessagePrefix + '快捷方式存在')
  if (-not (Test-Path -LiteralPath $Path)) { return }
  $shell = New-Object -ComObject WScript.Shell
  $shortcut = $shell.CreateShortcut($Path)
  if ($UseExecutable) {
    Assert-Equal ([string]$shortcut.TargetPath) (Join-Path $ExpectedRoot 'PowerSavingPlan.exe') ($MessagePrefix + '目标为当前程序 exe')
    Assert-Equal ([string]$shortcut.Arguments) '' ($MessagePrefix + 'exe 快捷方式无额外参数')
  }
  else {
    Assert-Equal ([string]$shortcut.TargetPath) (Get-PowerSavingWScriptPath) ($MessagePrefix + '无 exe 时回退 wscript.exe')
    Assert-Equal ([string]$shortcut.Arguments) ('"' + (Join-Path $ExpectedRoot 'OpenPowerControl.vbs') + '"') ($MessagePrefix + '参数指向当前项目 VBS')
  }
  Assert-Equal ([string]$shortcut.WorkingDirectory) $ExpectedRoot ($MessagePrefix + '工作目录为当前项目')
  Assert-Equal ([string]$shortcut.IconLocation) ((Join-Path $ExpectedRoot 'PowerSavingIcon.ico') + ',0') ($MessagePrefix + '图标为当前项目图标')
  # 快捷方式说明写入会受系统代码页影响：中文环境精确校验，非中文环境只要求非空。
  $description = [string]$shortcut.Description
  $ansi = [System.Text.Encoding]::Default
  $canRoundTripChinese = ($ansi.GetString($ansi.GetBytes('打开')) -eq '打开')
  if ($canRoundTripChinese) {
    Assert-Equal $description '打开 PowerSavingPlan 功耗调节窗口' ($MessagePrefix + '描述正确')
  }
  else {
    Assert-True (-not [string]::IsNullOrWhiteSpace($description)) ($MessagePrefix + '描述已写入')
  }
}

$tempRoot = Resolve-PowerSavingProjectRoot -ProjectRoot (Join-Path $env:TEMP ('PowerSavingPlanInstallTest_' + [guid]::NewGuid().ToString('N')))
$rootOne = Join-Path $tempRoot 'Original Copy One'
$rootTwo = Join-Path $tempRoot 'New Copy Two'
$dataOne = Join-Path $tempRoot 'DataOne'
$dataTwo = Join-Path $tempRoot 'DataTwo'
$startMenuDir = Join-Path $tempRoot 'StartMenu'
$desktopDir = Join-Path $tempRoot 'Desktop'
$testRegistry = 'HKCU:\Software\Classes\powersavingplan-test-' + [guid]::NewGuid().ToString('N')
$brokenRegistry = 'HKCU:\Software\Classes\powersavingplan-test-' + [guid]::NewGuid().ToString('N')

try {
  New-Item -ItemType Directory -Path $tempRoot, $dataOne, $dataTwo -Force | Out-Null
  Copy-TestProject -Source $projectRoot -Destination $rootOne
  Copy-TestProject -Source $projectRoot -Destination $rootTwo
  $configMarkerOne = Join-Path $dataOne 'settings.json'
  $configMarkerTwo = Join-Path $dataTwo 'settings.json'
  Set-Content -LiteralPath $configMarkerOne -Value '{"MaximumTargetWatts":18,"AutoAdjust":true,"IsCustom":false}' -Encoding UTF8
  Set-Content -LiteralPath $configMarkerTwo -Value '{"MaximumTargetWatts":18,"AutoAdjust":true,"IsCustom":false}' -Encoding UTF8

  $expectedLauncherOne = Join-Path $rootOne 'OpenPowerControl.vbs'
  $expectedLauncherTwo = Join-Path $rootTwo 'OpenPowerControl.vbs'
  $wscript = Get-PowerSavingWScriptPath
  $expectedCommandOne = '"' + $wscript + '" "' + $expectedLauncherOne + '" "%1"'
  $expectedCommandTwo = '"' + (Join-Path $rootTwo 'PowerSavingPlan.exe') + '" "%1"'

  # 1. 首次安装（无 exe）：只创建开始菜单快捷方式，回退 VBS；不默认创建桌面快捷方式
  $result1 = Invoke-PowerSavingIntegration -Mode 'Install' -ProjectRoot $rootOne -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry -DataRoot $dataOne
  Assert-Equal $result1.Mode 'Install' '首次安装模式正确'
  Assert-Equal $result1.Shortcuts.Count 1 '默认只创建开始菜单快捷方式'
  Assert-Equal $result1.Shortcuts[0].Action 'Created' '开始菜单快捷方式标记为已创建'
  Assert-Equal $result1.Protocol.Action 'Created' '协议首次注册标记为已创建'
  Assert-Equal $result1.DataRoot $dataOne '安装结果记录数据目录'
  Assert-True (-not (Test-Path -LiteralPath (Join-Path $desktopDir 'PowerSavingPlan.lnk'))) '默认不创建桌面快捷方式'
  Assert-True (@(Get-ChildItem -LiteralPath $rootOne -Filter '*.lnk' -File).Count -eq 0) '程序目录不创建快捷方式'
  Assert-ShortcutSpec -Path (Join-Path $startMenuDir 'PowerSavingPlan.lnk') -ExpectedRoot $rootOne -UseExecutable $false -MessagePrefix '首次安装开始菜单'

  $protocol1 = Get-PowerSavingProtocolSnapshot -RegistryPath $testRegistry
  Assert-True $protocol1.Exists '测试协议键已创建'
  Assert-Equal $protocol1.Description 'URL:PowerSavingPlan' '协议默认说明正确'
  Assert-True $protocol1.UrlProtocolExists 'URL Protocol 空值存在'
  Assert-Equal $protocol1.UrlProtocolValue '' 'URL Protocol 值为空字符串'
  Assert-Equal $protocol1.DefaultIcon ('"' + (Join-Path $rootOne 'PowerSavingIcon.ico') + '"') '协议默认图标指向当前项目'
  Assert-Equal $protocol1.Command $expectedCommandOne '无 exe 时协议打开命令回退 VBS'

  # 2. 重复安装保持幂等
  $resultRepeat = Invoke-PowerSavingIntegration -Mode 'Repair' -ProjectRoot $rootOne -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry -DataRoot $dataOne
  Assert-Equal $resultRepeat.Shortcuts[0].Action 'Unchanged' '重复修复时开始菜单快捷方式保持不变'
  Assert-Equal $resultRepeat.Protocol.Action 'Unchanged' '重复修复时协议保持不变'

  # 3. Repair -DesktopShortcut 补建桌面快捷方式
  $resultDesktop = Invoke-PowerSavingIntegration -Mode 'Repair' -ProjectRoot $rootOne -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry -DataRoot $dataOne -DesktopShortcut
  Assert-Equal $resultDesktop.Shortcuts.Count 2 '启用 -DesktopShortcut 后创建桌面快捷方式'
  Assert-Equal $resultDesktop.Shortcuts[1].Action 'Created' '桌面快捷方式标记为已创建'
  Assert-ShortcutSpec -Path (Join-Path $desktopDir 'PowerSavingPlan.lnk') -ExpectedRoot $rootOne -UseExecutable $false -MessagePrefix '桌面快捷方式'

  # 4. 新路径带 exe 后运行修复：快捷方式与协议优先改指向 PowerSavingPlan.exe
  Set-Content -LiteralPath (Join-Path $rootTwo 'PowerSavingPlan.exe') -Value 'stub' -Encoding ASCII
  $resultMove = Invoke-PowerSavingIntegration -Mode 'Repair' -ProjectRoot $rootTwo -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry -DataRoot $dataTwo -DesktopShortcut
  Assert-Equal $resultMove.Shortcuts[0].Action 'Updated' '开始菜单快捷方式已迁移到副本二 exe'
  Assert-Equal $resultMove.Shortcuts[0].PreviousArguments ('"' + $expectedLauncherOne + '"') '开始菜单快捷方式记录原 VBS 参数'
  Assert-Equal $resultMove.Shortcuts[1].Action 'Updated' '桌面快捷方式已迁移到副本二 exe'
  Assert-Equal $resultMove.Protocol.Action 'Updated' '协议已迁移到副本二 exe'
  Assert-Equal $resultMove.Protocol.PreviousCommand $expectedCommandOne '协议迁移结果记录原 VBS 命令'
  Assert-ShortcutSpec -Path (Join-Path $startMenuDir 'PowerSavingPlan.lnk') -ExpectedRoot $rootTwo -UseExecutable $true -MessagePrefix '迁移后开始菜单'
  Assert-ShortcutSpec -Path (Join-Path $desktopDir 'PowerSavingPlan.lnk') -ExpectedRoot $rootTwo -UseExecutable $true -MessagePrefix '迁移后桌面'
  $protocol2 = Get-PowerSavingProtocolSnapshot -RegistryPath $testRegistry
  Assert-Equal $protocol2.Command $expectedCommandTwo '协议命令优先指向副本二 exe'
  Assert-Equal $protocol2.DefaultIcon ('"' + (Join-Path $rootTwo 'PowerSavingIcon.ico') + '"') '迁移后协议图标指向副本二'

  # 5. 从旧副本卸载：不删除副本二的快捷方式与协议，也不删除用户数据
  $resultOldUninstall = Invoke-PowerSavingUninstall -ProjectRoot $rootOne -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry -DataRoot $dataOne
  Assert-Equal $resultOldUninstall.Shortcuts[0].Action 'RetainedOtherOwner' '旧副本卸载保留已被副本二接管的开始菜单快捷方式'
  Assert-Equal $resultOldUninstall.Shortcuts[1].Action 'RetainedOtherOwner' '旧副本卸载保留已被副本二接管的桌面快捷方式'
  Assert-Equal $resultOldUninstall.Protocol.Action 'RetainedOtherOwner' '旧副本卸载保留已被副本二接管的协议'
  Assert-True (Test-Path -LiteralPath (Join-Path $startMenuDir 'PowerSavingPlan.lnk')) '副本二的开始菜单快捷方式仍在'
  Assert-True (Test-Path -LiteralPath $configMarkerOne) '卸载不删除用户配置文件'

  # 6. 有运行状态或待恢复事务时拒绝卸载且不修改任何注册
  $statePathTwo = Join-Path $dataTwo 'state.json'
  Set-Content -LiteralPath $statePathTwo -Value '{}' -Encoding UTF8
  Assert-Throws { Invoke-PowerSavingUninstall -ProjectRoot $rootTwo -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry -DataRoot $dataTwo } '存在运行状态时拒绝卸载'
  Assert-True (Test-Path -LiteralPath (Join-Path $startMenuDir 'PowerSavingPlan.lnk')) '拒绝卸载时开始菜单快捷方式未变'
  Assert-True (Test-Path -LiteralPath $testRegistry) '拒绝卸载时协议注册未变'
  Remove-Item -LiteralPath $statePathTwo -Force

  $transactionPathTwo = Join-Path $dataTwo 'power-plan-transaction.json'
  Set-Content -LiteralPath $transactionPathTwo -Value '{}' -Encoding UTF8
  Assert-Throws { Invoke-PowerSavingUninstall -ProjectRoot $rootTwo -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry -DataRoot $dataTwo } '存在待恢复事务时拒绝卸载'
  Assert-True (Test-Path -LiteralPath $testRegistry) '存在待恢复事务时协议注册未变'
  Remove-Item -LiteralPath $transactionPathTwo -Force

  # 7. 当前归属副本卸载：清理全部本副本快捷方式与协议，保留源码和数据
  $resultFinalUninstall = Invoke-PowerSavingUninstall -ProjectRoot $rootTwo -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry -DataRoot $dataTwo
  Assert-Equal $resultFinalUninstall.Shortcuts[0].Action 'Removed' '副本二开始菜单快捷方式已删除'
  Assert-Equal $resultFinalUninstall.Shortcuts[1].Action 'Removed' '副本二桌面快捷方式已删除'
  Assert-Equal $resultFinalUninstall.Protocol.Action 'Removed' '副本二协议注册已删除'
  Assert-True (-not (Test-Path -LiteralPath (Join-Path $startMenuDir 'PowerSavingPlan.lnk'))) '开始菜单快捷方式文件已不存在'
  Assert-True (-not (Test-Path -LiteralPath $testRegistry)) '协议注册表键已不存在'
  Assert-True (Test-Path -LiteralPath $configMarkerTwo) '卸载保留用户配置'
  Assert-True (Test-Path -LiteralPath (Join-Path $rootTwo 'PowerControlUi.ps1')) '卸载保留程序脚本'

  # 8. 重复卸载幂等
  $resultReuninstall = Invoke-PowerSavingUninstall -ProjectRoot $rootTwo -StartMenuDirectory $startMenuDir -DesktopDirectory $desktopDir -ProtocolRegistryPath $testRegistry -DataRoot $dataTwo
  Assert-Equal $resultReuninstall.Shortcuts[0].Action 'Missing' '重复卸载开始菜单快捷方式视为已不存在'
  Assert-Equal $resultReuninstall.Shortcuts[1].Action 'Missing' '重复卸载桌面快捷方式视为已不存在'
  Assert-Equal $resultReuninstall.Protocol.Action 'Missing' '重复卸载协议视为已不存在'

  # 9. 项目文件不完整时拒绝安装且不写入协议
  $brokenRoot = Join-Path $tempRoot '缺文件副本'
  New-Item -ItemType Directory -Path $brokenRoot -Force | Out-Null
  Copy-Item -LiteralPath (Join-Path $rootOne 'PowerControlUi.ps1') -Destination (Join-Path $brokenRoot 'PowerControlUi.ps1') -Force
  try {
    Assert-Throws { Invoke-PowerSavingIntegration -Mode 'Install' -ProjectRoot $brokenRoot -StartMenuDirectory (Join-Path $tempRoot 'BadStartMenu') -DesktopDirectory (Join-Path $tempRoot 'BadDesktop') -ProtocolRegistryPath $brokenRegistry -DataRoot (Join-Path $tempRoot 'BadData') } '缺少项目文件时拒绝安装'
    Assert-True (-not (Test-Path -LiteralPath $brokenRegistry)) '缺少项目文件时不创建协议注册'
  }
  finally {
    if (Test-Path -LiteralPath $brokenRegistry) { Remove-Item -LiteralPath $brokenRegistry -Recurse -Force }
  }
}
finally {
  foreach ($key in @($testRegistry, $brokenRegistry)) {
    if (Test-Path -LiteralPath $key) { Remove-Item -LiteralPath $key -Recurse -Force -ErrorAction SilentlyContinue }
  }
  if (Test-Path -LiteralPath $tempRoot) { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Output ('完成，共 ' + $script:testFailures.Count + ' 项失败。')
if ($script:testFailures.Count -gt 0) { exit 1 }