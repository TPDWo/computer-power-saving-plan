# 全量代码审查回归测试。
# 覆盖 worker 身份与心跳、双配置保存回滚、托盘退出前通知收尾、标题栏拖动收起。
# 仅使用临时目录、当前测试进程和模拟通知展示，不触碰正式配置或真实电源方案。

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $projectRoot 'ProcessMutex.ps1')
. (Join-Path $projectRoot 'AtomicFileWrite.ps1')
. (Join-Path $projectRoot 'SettingsValidation.ps1')
. (Join-Path $projectRoot 'LinkageMode.ps1')
. (Join-Path $projectRoot 'Notifications.ps1')

$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ('PowerSavingPlanAuditTest_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
$LogDir = Join-Path $tempDir 'logs'
$LogPath = Join-Path $LogDir 'power-saving.log'
$script:testFailures = New-Object 'System.Collections.Generic.List[string]'
$script:assertCount = 0

function Assert-True {
  param([bool]$Condition, [string]$Message)
  $script:assertCount += 1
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
  $script:assertCount += 1
  if ([string]$Actual -ne [string]$Expected) {
    $script:testFailures.Add(("{0} 实际=[{1}] 期望=[{2}]" -f $Message, $Actual, $Expected))
    Write-Output ('失败：' + $Message + ' 实际=' + [string]$Actual + ' 期望=' + [string]$Expected)
  }
  else {
    Write-Output ('通过：' + $Message)
  }
}

try {
  # 1. UI 与 worker 使用相同的进程身份和心跳健康标准。
  $currentProcess = Get-Process -Id $PID
  $now = [DateTime]::UtcNow
  $healthyState = [pscustomobject]@{
    WorkerPid = $PID
    WorkerInstanceId = 'current-test-instance'
    WorkerStartTimeUtc = $currentProcess.StartTime.ToUniversalTime().ToString('o')
    HeartbeatUtc = $now.ToString('o')
  }
  $staleState = [pscustomobject]@{
    WorkerPid = $PID
    WorkerInstanceId = 'current-test-instance'
    WorkerStartTimeUtc = $currentProcess.StartTime.ToUniversalTime().ToString('o')
    HeartbeatUtc = $now.AddMinutes(-5).ToString('o')
  }
  $reusedPidState = [pscustomobject]@{
    WorkerPid = $PID
    WorkerInstanceId = 'old-test-instance'
    WorkerStartTimeUtc = $currentProcess.StartTime.ToUniversalTime().AddMinutes(-10).ToString('o')
    HeartbeatUtc = $now.ToString('o')
  }
  Assert-True (Test-PowerSettingsWorkerAlive -State $healthyState -NowUtc $now) '身份匹配且心跳新鲜时应识别为运行中'
  Assert-True (-not (Test-PowerSettingsWorkerAlive -State $staleState -NowUtc $now)) '进程仍在但心跳过期时应识别为异常'
  Assert-True (-not (Test-PowerSettingsWorkerAlive -State $reusedPidState -NowUtc $now)) 'PID 相同但进程启动时间不匹配时应拒绝复用状态'
  Assert-True (-not (Test-PowerSettingsWorkerAlive -State ([pscustomobject]@{ WorkerPid = $PID; WorkerStartTimeUtc = ''; HeartbeatUtc = '' }) -NowUtc $now)) '缺少身份或心跳字段的旧状态不能直接视为健康'

  # 2. 第二份设置保存失败时，第一份设置必须保持原内容和原修订号。
  $powerPath = Join-Path $tempDir 'settings.json'
  $linkagePath = Join-Path $tempDir 'linkage-settings.json'
  $null = Save-PowerSettingsFile -Path $powerPath -MaximumTargetWatts 18 -AutoAdjust $true -IsCustom $false
  $null = Save-LinkageSettingsFile -Path $linkagePath -Mode 'Manual'
  $beforePowerBytes = [System.IO.File]::ReadAllBytes($powerPath)
  $beforeLinkageBytes = [System.IO.File]::ReadAllBytes($linkagePath)
  $realSaveLinkage = (Get-Item Function:\Save-LinkageSettingsFile).ScriptBlock
  function Save-LinkageSettingsFile { param([string]$Path, [string]$Mode) throw '模拟联动配置写入失败' }
  $saveThrew = $false
  try {
    if (Get-Command Save-UserPreferenceSettings -ErrorAction SilentlyContinue) {
      Save-UserPreferenceSettings -PowerPath $powerPath -MaximumTargetWatts 12 -AutoAdjust $false -IsCustom $true -LinkagePath $linkagePath -LinkageMode 'Toolbox'
    }
    else {
      Save-PowerSettingsFile -Path $powerPath -MaximumTargetWatts 12 -AutoAdjust $false -IsCustom $true
      Save-LinkageSettingsFile -Path $linkagePath -Mode 'Toolbox'
    }
  }
  catch { $saveThrew = $true }
  Assert-True $saveThrew '联动配置保存失败应向调用方报错'
  $afterPowerBytes = [System.IO.File]::ReadAllBytes($powerPath)
  $afterLinkageBytes = [System.IO.File]::ReadAllBytes($linkagePath)
  Assert-Equal ([Convert]::ToBase64String($afterPowerBytes)) ([Convert]::ToBase64String($beforePowerBytes)) '第二份配置失败后第一份配置应逐字节回滚'
  Assert-Equal ([Convert]::ToBase64String($afterLinkageBytes)) ([Convert]::ToBase64String($beforeLinkageBytes)) '失败的联动配置不应覆盖原内容'
  Set-Item -LiteralPath Function:\Save-LinkageSettingsFile -Value $realSaveLinkage
  $successResult = Save-UserPreferenceSettings -PowerPath $powerPath -MaximumTargetWatts 12 -AutoAdjust $false -IsCustom $true -LinkagePath $linkagePath -LinkageMode 'Toolbox'
  $savedPower = Read-PowerSettingsFile -Path $powerPath
  $savedLinkage = Read-LinkageSettingsFile -Path $linkagePath
  Assert-Equal $successResult.Power.Revision 2 '成功保存应返回本次功耗修订号'
  Assert-Equal $savedPower.MaximumTargetWatts 12 '成功保存后功耗值应更新'
  Assert-Equal $savedPower.AutoAdjust 'False' '成功保存后自动调节标记应更新'
  Assert-Equal $savedLinkage.Mode 'Toolbox' '成功保存后联动模式应更新'
  Assert-Equal @([System.IO.Directory]::GetFiles($tempDir, '*.transaction.*.bak')).Count 0 '配置事务完成后不应遗留备份文件'
  Assert-Equal @([System.IO.Directory]::GetFiles($tempDir, '*.rollback.*.tmp*')).Count 0 '配置事务完成后不应遗留回滚临时文件'

  # 3. 托盘退出前的最后一次处理不能只取三条而遗留后续通知。
  $queueDir = Join-Path $tempDir 'notification-queue'
  $script:sentNotifications = New-Object 'System.Collections.Generic.List[string]'
  function Show-NotificationNow {
    param([string]$Title, [string]$Message, [bool]$Silent, [object]$TrayIcon, [string]$LogPath)
    $script:sentNotifications.Add([string]$Title)
    return $true
  }
  1..5 | ForEach-Object {
    $null = Send-NotificationRequest -Title ('测试通知' + $_) -Message '临时队列测试' -QueueDir $queueDir -LogPath $LogPath
  }
  if (Get-Command Complete-NotificationQueue -ErrorAction SilentlyContinue) {
    $processed = Complete-NotificationQueue -QueueDir $queueDir -LogPath $LogPath
  }
  else {
    $processed = Invoke-NotificationQueue -QueueDir $queueDir -LogPath $LogPath
  }
  Assert-Equal $processed 5 '退出收报应处理队列内全部五条通知'
  Assert-Equal $script:sentNotifications.Count 5 '五条通知都应交给展示层'
  Assert-Equal @(Get-PendingNotificationRequests -QueueDir $queueDir).Count 0 '退出收队后通知队列应为空'

  # 4. 标题栏拖动前必须走统一收起函数，不能直接隐藏面板而丢失下边锚点。
  $uiPath = Join-Path $projectRoot 'PowerControlUi.ps1'
  $uiSource = [System.IO.File]::ReadAllText($uiPath, [System.Text.Encoding]::UTF8)
  $headerStart = $uiSource.IndexOf('$headerGrid.Add_MouseLeftButtonDown({')
  $headerEnd = $uiSource.IndexOf('$window.Add_KeyDown({', $headerStart)
  Assert-True ($headerStart -ge 0 -and $headerEnd -gt $headerStart) '应能定位标题栏拖动事件'
  if ($headerStart -ge 0 -and $headerEnd -gt $headerStart) {
    $headerHandler = $uiSource.Substring($headerStart, $headerEnd - $headerStart)
    Assert-True ($headerHandler.Contains('Set-CustomPanelExpanded -Expanded $false')) '拖动标题栏前应通过统一函数收起自定义栏'
    Assert-True (-not $headerHandler.Contains("customPanel.Visibility = 'Collapsed'")) '拖动事件不应绕过统一定位直接隐藏自定义栏'
  }
}
finally {
  Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:testFailures.Count -gt 0) {
  throw ("全量审查回归测试失败：" + ($script:testFailures -join '；'))
}
Write-Output ("全量审查回归测试通过：{0} 项断言。" -f $script:assertCount)