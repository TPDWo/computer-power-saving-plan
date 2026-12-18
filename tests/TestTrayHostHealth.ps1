# TestTrayHostHealth.ps1
# 验证托盘宿主就绪记录、心跳健康检查、残留宿主清理边界与关键生产代码接线。

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $projectRoot 'AtomicFileWrite.ps1')
. (Join-Path $projectRoot 'UiLauncher.ps1')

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

$tempDir = Join-Path $env:TEMP ('PowerSavingPlanTrayHealthTest_' + [guid]::NewGuid().ToString('N'))
try {
  New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
  $readyPath = Join-Path $tempDir 'ui-host.ready'
  $now = [DateTime]::UtcNow
  $current = Get-Process -Id $PID

  # 1. 正常 ready 记录写入、解析与健康判定
  $written = Write-TrayHostReadyRecord -Path $readyPath -ProcessId $PID -HeartbeatUtc $now -ProcessStartUtc $current.StartTime.ToUniversalTime()
  Assert-True ($written -eq $true -and (Test-Path -LiteralPath $readyPath)) '应写入托盘宿主 ready JSON 记录'
  $raw = Get-Content -LiteralPath $readyPath -Raw -Encoding UTF8 | ConvertFrom-Json
  Assert-Equal $raw.Version 2 'ready 记录版本为 2'
  Assert-Equal $raw.Pid $PID 'ready 记录 PID 正确'
  Assert-True (Test-TrayHostHealthy -ReadyPath $readyPath -NowUtc $now) '当前进程、最新心跳应判定为健康'

  $record = Read-TrayHostReadyRecord -Path $readyPath
  Assert-True ($null -ne $record -and [bool]$record.Legacy -eq $false -and [int]$record.Pid -eq $PID) '应能解析新版 ready 记录'

  # 2. 心跳过期、未来异常与进程身份不匹配
  Assert-True (-not (Test-TrayHostHealthy -ReadyPath $readyPath -NowUtc $now.AddSeconds(16))) '心跳超过 15 秒应判定为不健康'
  Assert-True (-not (Test-TrayHostHealthy -ReadyPath $readyPath -NowUtc $now.AddSeconds(-6))) '心跳来自未来超过 5 秒应判定为不健康'
  $badStart = $current.StartTime.ToUniversalTime().AddSeconds(5)
  [void](Write-TrayHostReadyRecord -Path $readyPath -ProcessId $PID -HeartbeatUtc $now -ProcessStartUtc $badStart)
  Assert-True (-not (Test-TrayHostHealthy -ReadyPath $readyPath -NowUtc $now)) 'PID 相同但启动时间不匹配应判定为不健康'

  # 3. 旧格式、损坏文件、缺失文件与无效写入
  [System.IO.File]::WriteAllText($readyPath, [string]$PID, (New-Object System.Text.UTF8Encoding($true)))
  $legacy = Read-TrayHostReadyRecord -Path $readyPath
  Assert-True ($null -ne $legacy -and [bool]$legacy.Legacy -eq $true -and [int]$legacy.Pid -eq $PID) '应识别旧版纯 PID ready 文件'
  Assert-True (-not (Test-TrayHostHealthy -ReadyPath $readyPath -NowUtc $now)) '旧版纯 PID ready 文件不应视为健康'

  [System.IO.File]::WriteAllText($readyPath, '{bad json', (New-Object System.Text.UTF8Encoding($true)))
  Assert-True ($null -eq (Read-TrayHostReadyRecord -Path $readyPath)) '损坏 ready 文件应返回空'
  Assert-True (-not (Test-TrayHostHealthy -ReadyPath $readyPath -NowUtc $now)) '损坏 ready 文件不应视为健康'
  Assert-True (-not (Test-TrayHostHealthy -ReadyPath (Join-Path $tempDir 'missing.ready') -NowUtc $now)) '缺失 ready 文件不应视为健康'

  $invalidPath = Join-Path $tempDir 'invalid.ready'
  Assert-True ((Write-TrayHostReadyRecord -Path $invalidPath -ProcessId 2147483647 -HeartbeatUtc $now) -eq $false) '不存在的 PID 写入应返回失败'
  Assert-True (-not (Test-Path -LiteralPath $invalidPath)) '无效 PID 不应生成 ready 文件'

  # 4. 残留宿主清理不应误杀不存在或非本程序的进程
  $notStopped = Stop-StalePowerSavingTrayHost -ReadyPath $readyPath -ScriptPath ''
  Assert-True ($notStopped -eq $false) '损坏 ready 文件不会触发误杀'
  [System.IO.File]::WriteAllText($readyPath, '2147483647', (New-Object System.Text.UTF8Encoding($true)))
  Assert-True (-not (Stop-StalePowerSavingTrayHost -ReadyPath $readyPath -ScriptPath '')) '不存在的 PID 不会触发清理'
  Assert-True ((Test-PowerSavingTrayHostOwnership -ProcessId $PID -ScriptPath (Join-Path $projectRoot 'PowerControlUi.ps1')) -eq $false) '普通测试进程不应被识别为托盘宿主'

  # 5. 关键生产代码接线回归
  $uiSource = [System.IO.File]::ReadAllText((Join-Path $projectRoot 'PowerControlUi.ps1'), [System.Text.Encoding]::UTF8)
  $workerSource = [System.IO.File]::ReadAllText((Join-Path $projectRoot 'PowerSavingWorker.ps1'), [System.Text.Encoding]::UTF8)
  $notificationSource = [System.IO.File]::ReadAllText((Join-Path $projectRoot 'Notifications.ps1'), [System.Text.Encoding]::UTF8)
  Assert-True ($uiSource.Contains('function Exit-TraySession')) '托盘界面应定义统一退出函数'
  Assert-True ($uiSource.Contains("Exit-TraySession -Reason '菜单关闭程序'")) '关闭程序菜单应调用统一退出函数'
  Assert-True ($uiSource.Contains('Write-TrayHostReadyRecord -Path $ReadyPath -HeartbeatUtc')) '托盘宿主就绪与心跳应写新版 ready 记录'
  Assert-True ($uiSource.Contains('Test-TrayHostHealthy -ReadyPath $ReadyPath')) 'ShowRequest 应检查托盘宿主健康状态'
  Assert-True ($uiSource.Contains('[System.Environment]::Exit(0)')) '托盘宿主退出末尾应强制结束进程'
  Assert-True ($workerSource.Contains('Test-TrayHostHealthy -ReadyPath $TrayHostReadyPath')) 'worker 应看门狗检查托盘健康'
  Assert-True ($workerSource.Contains('Stop-StalePowerSavingTrayHost -ReadyPath $TrayHostReadyPath')) 'worker 应清理失联残留托盘宿主'
  Assert-True ($workerSource.Contains('Clear-SystemToastNotification -LogPath $LogPath')) 'worker 启动时应清理旧状态通知'
  Assert-True ($notificationSource.Contains('History.Remove($NotificationToastTag, $NotificationToastTag, $NotificationToastAppId)')) 'Toast 失败时应清理同标识旧通知'
}
finally {
  Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:testFailures.Count -gt 0) {
  Write-Output ('托盘宿主健康测试失败：' + $script:testFailures.Count + ' 项。')
  exit 1
}
Write-Output '托盘宿主健康测试通过。'
exit 0