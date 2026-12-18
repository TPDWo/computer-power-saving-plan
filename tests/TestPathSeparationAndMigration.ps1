# TestPathSeparationAndMigration.ps1
# 验证程序目录与用户数据目录解析、环境变量测试隔离、通知默认路径、英文品牌更名、
# 新协议、生产代码纯净度，以及旧版数据导入规则；不触碰正式用户数据目录和真实电源方案。

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $projectRoot 'PathConfig.ps1')
. (Join-Path $projectRoot 'AtomicFileWrite.ps1')
. (Join-Path $projectRoot 'SettingsValidation.ps1')
. (Join-Path $projectRoot 'LinkageMode.ps1')

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('PowerSavingPlanPathTest_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
$previousDataRootOverride = $env:POWER_SAVING_PLAN_DATA_ROOT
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

try {
  $isElevated = Test-PowerSavingPlanProcessElevated

  # 1. 默认数据目录固定在 LocalAppData\PowerSavingPlan，不随程序目录变化
  if ($null -eq $previousDataRootOverride) { Remove-Item Env:POWER_SAVING_PLAN_DATA_ROOT -ErrorAction SilentlyContinue }
  else { $env:POWER_SAVING_PLAN_DATA_ROOT = $previousDataRootOverride }
  $defaultPaths = Get-PowerSavingPlanPaths -ProgramRoot $projectRoot
  $expectedDefault = Join-Path ([System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::LocalApplicationData)) 'PowerSavingPlan'
  Assert-Equal $defaultPaths.DataRoot $expectedDefault '默认数据目录位于当前用户 LocalAppData'
  Assert-Equal $defaultPaths.ProgramRoot $projectRoot '程序目录解析正确'
  Assert-Equal $defaultPaths.SettingsPath (Join-Path $expectedDefault 'settings.json') '配置路径为英文文件名'
  Assert-Equal $defaultPaths.LinkageSettingsPath (Join-Path $expectedDefault 'linkage-settings.json') '联动配置路径为英文文件名'
  Assert-Equal $defaultPaths.StatePath (Join-Path $expectedDefault 'state.json') '状态路径为英文文件名'
  Assert-Equal $defaultPaths.TransactionPath (Join-Path $expectedDefault 'power-plan-transaction.json') '事务路径为英文文件名'
  Assert-Equal $defaultPaths.LogDir (Join-Path $expectedDefault 'logs') '日志目录为英文名称'
  Assert-Equal $defaultPaths.LogPath (Join-Path $expectedDefault 'logs\power-saving.log') '日志路径为英文文件名'
  Assert-Equal $defaultPaths.NotificationQueueDir (Join-Path $expectedDefault 'notification-queue') '通知队列目录为英文名称'
  Assert-Equal $defaultPaths.TrayIconPath (Join-Path $projectRoot 'PowerTrayIcon.ico') '托盘图标仍从程序目录读取'
  Assert-Equal $defaultPaths.LogoPath (Join-Path $projectRoot 'PowerSavingIcon.png') '通知图片仍从程序目录读取'
  Assert-Equal $defaultPaths.AppIconPath (Join-Path $projectRoot 'PowerSavingIcon.ico') '应用图标仍从程序目录读取'
  Assert-Equal $defaultPaths.ExecutablePath (Join-Path $projectRoot 'PowerSavingPlan.exe') '启动器路径从程序目录解析'

  # 2. 非提权进程支持环境变量隔离，且只解析路径不创建目录；相对路径被拒绝
  $isolatedRoot = Join-Path $tempRoot '尚未创建的数据目录'
  $env:POWER_SAVING_PLAN_DATA_ROOT = $isolatedRoot
  $isolatedPaths = Get-PowerSavingPlanPaths -ProgramRoot $projectRoot
  if ($isElevated) {
    Assert-Equal $isolatedPaths.DataRoot $expectedDefault '提权进程忽略测试数据目录环境变量'
  }
  else {
    Assert-Equal $isolatedPaths.DataRoot $isolatedRoot '非提权进程采用测试数据目录覆盖'
    Assert-Equal $isolatedPaths.SettingsPath (Join-Path $isolatedRoot 'settings.json') '覆盖后配置路径正确'
    Assert-Equal $isolatedPaths.LogDir (Join-Path $isolatedRoot 'logs') '覆盖后日志目录正确'
    Assert-True (-not (Test-Path -LiteralPath $isolatedRoot)) '仅解析路径不会创建数据目录'
    $env:POWER_SAVING_PLAN_DATA_ROOT = 'relative\data'
    Assert-Throws { Get-PowerSavingPlanPaths -ProgramRoot $projectRoot } '相对路径的数据目录覆盖被拒绝'
  }

  # 3. 子进程实际加载 worker 和通知模块时，数据路径全部落在隔离目录，程序资源仍在程序目录
  $childDataRoot = Join-Path $tempRoot '子进程数据目录'
  $env:POWER_SAVING_PLAN_DATA_ROOT = $childDataRoot
  $env:TEST_PROJECT_ROOT = $projectRoot
  $probePath = Join-Path $tempRoot '路径探测.ps1'
  $probeContent = @'
$ErrorActionPreference = 'Stop'
$null = . (Join-Path $env:TEST_PROJECT_ROOT 'PowerSavingWorker.ps1')
$workerPaths = [pscustomobject]@{
  SettingsPath = $SettingsPath
  LogDir = $LogDir
  StatePath = $StatePath
  TransactionPath = $TransactionPath
  LinkageSettingsPath = $LinkageSettingsPath
  NotificationQueueDir = $NotificationQueueDir
  NotificationToastLogoPath = $NotificationToastLogoPath
  TrayIconPath = $AppPaths.TrayIconPath
  LogoPath = $AppPaths.LogoPath
  ControlMutexName = $ControlMutexName
  WorkerMutexName = $WorkerMutexName
}
$workerPaths | ConvertTo-Json -Compress
'@
  [System.IO.File]::WriteAllText($probePath, $probeContent, (New-Object System.Text.UTF8Encoding($true)))
  $probeOutput = @(& "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $probePath)
  Assert-True ($LASTEXITCODE -eq 0) '子进程加载 worker 路径探测成功'
  $probeJson = @($probeOutput | Where-Object { ([string]$_).Trim().StartsWith('{') }) | Select-Object -Last 1
  Assert-True ($null -ne $probeJson) '路径探测输出了 JSON'
  if ($null -ne $probeJson) {
    $probe = ([string]$probeJson | ConvertFrom-Json)
    if ($isElevated) {
      Assert-Equal $probe.SettingsPath (Join-Path $expectedDefault 'settings.json') '提权子进程 worker 使用默认用户数据目录'
    }
    else {
      Assert-Equal $probe.SettingsPath (Join-Path $childDataRoot 'settings.json') 'worker 配置路径走隔离数据目录'
      Assert-Equal $probe.LogDir (Join-Path $childDataRoot 'logs') 'worker 日志目录走隔离数据目录'
      Assert-Equal $probe.StatePath (Join-Path $childDataRoot 'state.json') 'worker 状态路径走隔离数据目录'
      Assert-Equal $probe.TransactionPath (Join-Path $childDataRoot 'power-plan-transaction.json') 'worker 事务路径走隔离数据目录'
      Assert-Equal $probe.NotificationQueueDir (Join-Path $childDataRoot 'notification-queue') 'worker 通知队列走隔离数据目录'
    }
    Assert-Equal $probe.TrayIconPath (Join-Path $projectRoot 'PowerTrayIcon.ico') 'worker 托盘图标走程序目录'
    Assert-Equal $probe.LogoPath (Join-Path $projectRoot 'PowerSavingIcon.png') 'worker 通知图片走程序目录'
    Assert-Equal $probe.NotificationToastLogoPath (Join-Path $projectRoot 'PowerSavingIcon.png') 'worker 通知 Toast 图片走程序目录'
    Assert-Equal $probe.ControlMutexName 'Global\PowerSavingPlan.Control' 'worker 控制互斥锁已更名'
    Assert-Equal $probe.WorkerMutexName 'Global\PowerSavingPlan.Worker' 'worker 互斥锁已更名'
  }
  Remove-Item Env:TEST_PROJECT_ROOT -ErrorAction SilentlyContinue

  # 4. 生产源码静态检查：产品名、协议、Toast 动作、无旧品牌与旧协议痕迹
  $uiSource = [System.IO.File]::ReadAllText((Join-Path $projectRoot 'PowerControlUi.ps1'), [System.Text.Encoding]::UTF8)
  $batterySource = [System.IO.File]::ReadAllText((Join-Path $projectRoot 'PowerSavingWorker.ps1'), [System.Text.Encoding]::UTF8)
  $notifySource = [System.IO.File]::ReadAllText((Join-Path $projectRoot 'Notifications.ps1'), [System.Text.Encoding]::UTF8)
  $installSource = [System.IO.File]::ReadAllText((Join-Path $projectRoot 'InstallMaintenance.ps1'), [System.Text.Encoding]::UTF8)
  $linkageSource = [System.IO.File]::ReadAllText((Join-Path $projectRoot 'LinkageMode.ps1'), [System.Text.Encoding]::UTF8)
  $uiLaunchSource = [System.IO.File]::ReadAllText((Join-Path $projectRoot 'UiLauncher.ps1'), [System.Text.Encoding]::UTF8)
  Assert-True ($uiSource.Contains('Text="PowerSavingPlan"')) '界面标题已更名为 PowerSavingPlan'
  Assert-True ($uiSource.Contains("HostTray.Text = 'PowerSavingPlan")) '托盘提示已更名为 PowerSavingPlan'
  Assert-True (-not $uiSource.Contains('Text="电池省电计划"')) '界面标题不再使用旧中文产品名'
  Assert-True ($notifySource.Contains('arguments=`"powersavingplan://adjust`"')) 'Toast 调整按钮使用新协议'
  Assert-True ($notifySource.Contains("NotificationToastTag = 'PowerSavingPlanStatus'")) 'Toast Tag 已去除旧品牌标识'
  Assert-True ($installSource.Contains("PowerSavingProtocolScheme = 'powersavingplan'")) '安装模块声明新协议名'
  Assert-True ($installSource.Contains("PowerSavingProtocolDescription = 'URL:PowerSavingPlan'")) '安装模块协议显示说明已更新'
  Assert-True (-not $installSource.Contains('LegacyProtocol')) '安装模块不保留旧协议兼容逻辑'
  Assert-True ($installSource.Contains("PowerSavingProductName = 'PowerSavingPlan'")) '安装模块产品名已更名'
  Assert-True ($batterySource.Contains("ControlMutexName = 'Global\PowerSavingPlan.Control'")) 'worker 控制互斥锁已更名'
  Assert-True ($uiSource.Contains("TrayMutexName = 'Local\PowerSavingPlan.TrayHost'")) '托盘互斥锁已更名'
  Assert-True ($uiSource.Contains("UiMutexName = 'Local\PowerSavingPlan.UiWindow'")) '界面互斥锁已更名'
  Assert-True ($uiLaunchSource.Contains("TaskNamePrefix = 'PowerSavingPlan-Ui'")) '临时计划任务前缀已更名'

  $productionScripts = @(
    'PathConfig.ps1', 'SettingsValidation.ps1', 'ProcessMutex.ps1', 'AtomicFileWrite.ps1', 'Notifications.ps1', 'SensorQuality.ps1',
    'ControlAlgorithm.ps1', 'WindowLayout.ps1', 'LinkageMode.ps1', 'UiLauncher.ps1', 'PowerSavingWorker.ps1', 'PowerControlUi.ps1',
    'InstallMaintenance.ps1', 'Install.ps1', 'Repair.ps1', 'Uninstall.ps1', 'ImportLegacyData.ps1'
  )
  $traces = New-Object System.Collections.Generic.List[string]
  foreach ($name in $productionScripts) {
    $text = [System.IO.File]::ReadAllText((Join-Path $projectRoot $name), [System.Text.Encoding]::UTF8)
    if ($text.Contains('豆包')) { $traces.Add($name + '：含中文旧品牌词') }
    if ($text -match '(?i)doubao') { $traces.Add($name + '：含旧品牌标识') }
    if ($text.Contains('电脑省电计划') -or $text.Contains('电池省电计划')) { $traces.Add($name + '：含旧中文产品名') }
    if ($text.Contains('ComputerPowerSavingPlan') -or $text.Contains('Computer power-saving plan')) { $traces.Add($name + '：含旧英文产品名') }
    if ($text -match 'computer-power-saving-plan') { $traces.Add($name + '：含旧协议') }
    if ($text -match 'doubao-battery-saver') { $traces.Add($name + '：含旧协议') }
  }
  Assert-True ($traces.Count -eq 0) ('生产脚本旧品牌/旧协议痕迹检查通过' + $(if ($traces.Count -gt 0) { '：' + ($traces -join '；') } else { '' }))

  foreach ($vbsName in @('OpenPowerControl.vbs', 'StartPowerTray.vbs')) {
    $bytes = [System.IO.File]::ReadAllBytes((Join-Path $projectRoot $vbsName))
    $vbsText = [System.Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2)
    Assert-True ($vbsText.Contains('PowerSavingPlan')) ($vbsName + ' 提示标题已更名')
    Assert-True ($vbsText.Contains('PowerControlUi.ps1')) ($vbsName + ' 调用新界面脚本')
    Assert-True (-not ($vbsText -match '(?i)doubao|豆包|电脑省电计划|电池省电计划')) ($vbsName + ' 不含旧品牌名称')
  }

  # 5. 旧版数据导入：只导入稳定配置和日志，不覆盖已有目标，不导入运行状态/事务/请求/队列
  $legacyRoot = Join-Path $tempRoot '旧版程序目录'
  $legacyLogDir = Join-Path $legacyRoot '日志'
  New-Item -ItemType Directory -Path $legacyLogDir -Force | Out-Null
  $null = Save-PowerSettingsFile -Path (Join-Path $legacyRoot '功耗设置.json') -MaximumTargetWatts 17.5 -AutoAdjust $false -IsCustom $true
  $null = Save-LinkageSettingsFile -Path (Join-Path $legacyRoot '联动设置.json') -Mode 'Toolbox'
  [System.IO.File]::WriteAllText((Join-Path $legacyRoot '控制算法记忆.json'), '{"Version":1,"Note":"legacy"}', (New-Object System.Text.UTF8Encoding($true)))
  [System.IO.File]::WriteAllText((Join-Path $legacyLogDir '省电日志.txt'), "legacy log line`r`n", (New-Object System.Text.UTF8Encoding($true)))
  [System.IO.File]::WriteAllText((Join-Path $legacyLogDir '省电日志_旧.txt'), "legacy old log line`r`n", (New-Object System.Text.UTF8Encoding($true)))
  [System.IO.File]::WriteAllText((Join-Path $legacyLogDir '采样记录.csv'), "time,watts`r`n2026-12-18 00:00:00,17.5`r`n", (New-Object System.Text.UTF8Encoding($true)))
  [System.IO.File]::WriteAllText((Join-Path $legacyLogDir '采样记录_旧.csv'), "time,watts`r`n2026-12-17 00:00:00,17.0`r`n", (New-Object System.Text.UTF8Encoding($true)))
  [System.IO.File]::WriteAllText((Join-Path $legacyLogDir '当前状态.txt'), '状态：运行中', (New-Object System.Text.UTF8Encoding($true)))
  foreach ($runtimeName in @('运行状态.json', '电源方案事务.json', '停止省电.request', '联动重新开始.request', '界面主机.ready', '显示功耗窗口.request')) {
    [System.IO.File]::WriteAllText((Join-Path $legacyRoot $runtimeName), 'runtime', (New-Object System.Text.UTF8Encoding($true)))
  }
  $legacyQueue = Join-Path $legacyRoot '通知队列'
  New-Item -ItemType Directory -Path $legacyQueue -Force | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $legacyQueue 'queue.json'), '{}', (New-Object System.Text.UTF8Encoding($true)))

  $migrationDataRoot = Join-Path $tempRoot '迁移目标数据目录'
  $migrationOutput = @(& (Join-Path $projectRoot 'ImportLegacyData.ps1') -LegacyRoot $legacyRoot -DataRoot $migrationDataRoot)
  $migrationSummary = @($migrationOutput | Where-Object { $_ -is [pscustomobject] -and $null -ne $_.PSObject.Properties['ImportedCount'] }) | Select-Object -Last 1
  Assert-True ($null -ne $migrationSummary) '旧数据导入脚本返回汇总对象'
  if ($null -ne $migrationSummary) {
    Assert-Equal $migrationSummary.ImportedCount 7 '首次导入包含 3 项配置和 4 项日志共 7 项'
    Assert-Equal $migrationSummary.SkippedExistingCount 0 '首次导入没有目标已存在跳过项'
    Assert-Equal $migrationSummary.SkippedInvalidCount 0 '首次导入没有无效跳过项'
  }
  Assert-True (Test-Path -LiteralPath (Join-Path $migrationDataRoot 'settings.json')) '功耗设置已导入为 settings.json'
  Assert-True (Test-Path -LiteralPath (Join-Path $migrationDataRoot 'linkage-settings.json')) '联动设置已导入为 linkage-settings.json'
  Assert-True (Test-Path -LiteralPath (Join-Path $migrationDataRoot 'control-memory.json')) '控制算法记忆已导入为 control-memory.json'
  Assert-True (Test-Path -LiteralPath (Join-Path $migrationDataRoot 'logs\power-saving.log')) '省电日志已导入为 logs\power-saving.log'
  Assert-True (Test-Path -LiteralPath (Join-Path $migrationDataRoot 'logs\power-saving.old.log')) '旧省电日志已导入为 logs\power-saving.old.log'
  Assert-True (Test-Path -LiteralPath (Join-Path $migrationDataRoot 'logs\sensor-samples.csv')) '采样记录已导入为 logs\sensor-samples.csv'
  Assert-True (Test-Path -LiteralPath (Join-Path $migrationDataRoot 'logs\sensor-samples.old.csv')) '旧采样记录已导入为 logs\sensor-samples.old.csv'
  $importedSettings = Read-PowerSettingsFile -Path (Join-Path $migrationDataRoot 'settings.json')
  Assert-True ($importedSettings.Success -and [math]::Abs([double]$importedSettings.MaximumTargetWatts - 17.5) -lt 1e-9 -and $importedSettings.AutoAdjust -eq $false -and $importedSettings.IsCustom -eq $true) '导入后的功耗设置内容保持正确'
  $importedLinkage = Read-LinkageSettingsFile -Path (Join-Path $migrationDataRoot 'linkage-settings.json')
  Assert-True ($importedLinkage.Success -and $importedLinkage.Mode -eq 'Toolbox') '导入后的联动设置内容保持正确'
  foreach ($runtimeName in @('state.json', 'power-plan-transaction.json', 'stop-power-saving.request', 'linkage-rearm.request', 'ui-host.ready', 'show-power-window.request', 'logs\current-status.txt', 'notification-queue')) {
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $migrationDataRoot $runtimeName))) ('未导入运行态或队列：' + $runtimeName)
  }

  # 修改目标已有配置后再次导入，应跳过已存在文件而不覆盖内容
  [System.IO.File]::WriteAllText((Join-Path $migrationDataRoot 'settings.json'), '{"marker":"keep"}', (New-Object System.Text.UTF8Encoding($true)))
  $migrationOutput2 = @(& (Join-Path $projectRoot 'ImportLegacyData.ps1') -LegacyRoot $legacyRoot -DataRoot $migrationDataRoot)
  $migrationSummary2 = @($migrationOutput2 | Where-Object { $_ -is [pscustomobject] -and $null -ne $_.PSObject.Properties['ImportedCount'] }) | Select-Object -Last 1
  Assert-Equal $migrationSummary2.ImportedCount 0 '再次导入不覆盖已有目标'
  Assert-Equal $migrationSummary2.SkippedExistingCount 7 '再次导入七项均因目标已存在跳过'
  Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $migrationDataRoot 'settings.json'), [System.Text.Encoding]::UTF8)) '{"marker":"keep"}' '已有目标配置文件内容未被覆盖'

  # 无效旧配置跳过并报告，不影响其他有效文件导入
  $invalidLegacyRoot = Join-Path $tempRoot '含无效配置的旧目录'
  $invalidLogDir = Join-Path $invalidLegacyRoot '日志'
  New-Item -ItemType Directory -Path $invalidLogDir -Force | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $invalidLegacyRoot '功耗设置.json'), '{bad json', (New-Object System.Text.UTF8Encoding($true)))
  [System.IO.File]::WriteAllText((Join-Path $invalidLegacyRoot '联动设置.json'), '{"SchemaVersion":1,"Mode":"NotAMode"}', (New-Object System.Text.UTF8Encoding($true)))
  [System.IO.File]::WriteAllText((Join-Path $invalidLogDir '省电日志.txt'), "valid log`r`n", (New-Object System.Text.UTF8Encoding($true)))
  $invalidDataRoot = Join-Path $tempRoot '无效配置目标目录'
  $invalidOutput = @(& (Join-Path $projectRoot 'ImportLegacyData.ps1') -LegacyRoot $invalidLegacyRoot -DataRoot $invalidDataRoot)
  $invalidSummary = @($invalidOutput | Where-Object { $_ -is [pscustomobject] -and $null -ne $_.PSObject.Properties['ImportedCount'] }) | Select-Object -Last 1
  Assert-Equal $invalidSummary.SkippedInvalidCount 2 '无效功耗设置和非法联动设置被跳过'
  Assert-Equal $invalidSummary.ImportedCount 1 '有效日志仍被导入'
  Assert-True (-not (Test-Path -LiteralPath (Join-Path $invalidDataRoot 'settings.json'))) '无效功耗设置未导入'
  Assert-True (-not (Test-Path -LiteralPath (Join-Path $invalidDataRoot 'linkage-settings.json'))) '非法联动设置未导入'
  Assert-True (Test-Path -LiteralPath (Join-Path $invalidDataRoot 'logs\power-saving.log')) '有效日志已导入为 logs\power-saving.log'
}
finally {
  if ($null -eq $previousDataRootOverride) { Remove-Item Env:POWER_SAVING_PLAN_DATA_ROOT -ErrorAction SilentlyContinue }
  else { $env:POWER_SAVING_PLAN_DATA_ROOT = $previousDataRootOverride }
  Remove-Item Env:TEST_PROJECT_ROOT -ErrorAction SilentlyContinue
  if (Test-Path -LiteralPath $tempRoot) { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Output ('完成，共 ' + $script:testFailures.Count + ' 项失败。')
if ($script:testFailures.Count -gt 0) { exit 1 }