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
  $healthCheck = Get-TrayHostHealthCheck -ReadyPath $readyPath -NowUtc $now
  Assert-True ([bool]$healthCheck.Healthy -and [string]::IsNullOrEmpty([string]$healthCheck.Reason)) '健康检查应返回健康状态且原因为空'

  # 1.1 看门狗防抖判定：连续失败达到阈值并持续足够时间才确认失联
  Assert-True (-not (Test-TrayHostUnhealthyConfirmed -FailureCount 1 -UnhealthySeconds 60 -FailureThreshold 3 -ConfirmSeconds 10)) '单次失败即使持续很久也不应确认失联'
  Assert-True (-not (Test-TrayHostUnhealthyConfirmed -FailureCount 2 -UnhealthySeconds 60 -FailureThreshold 3 -ConfirmSeconds 10)) '两次失败不应确认失联'
  Assert-True (-not (Test-TrayHostUnhealthyConfirmed -FailureCount 3 -UnhealthySeconds 5 -FailureThreshold 3 -ConfirmSeconds 10)) '连续三次但持续时间不足不应确认失联'
  Assert-True (Test-TrayHostUnhealthyConfirmed -FailureCount 3 -UnhealthySeconds 10 -FailureThreshold 3 -ConfirmSeconds 10) '连续三次且持续达到 10 秒应确认失联'

  # 1.2 并发原子替换心跳文件时，共享读取不应出现瞬时共享冲突导致的空结果
  $raceSeedPath = Join-Path $tempDir 'race-seed.json'
  $racePath = Join-Path $tempDir 'race.ready'
  [void](Write-TrayHostReadyRecord -Path $raceSeedPath -ProcessId $PID -HeartbeatUtc $now -ProcessStartUtc $current.StartTime.ToUniversalTime())
  [System.IO.File]::Copy($raceSeedPath, $racePath, $true)
  $raceWriterPath = Join-Path $tempDir 'race-writer.ps1'
  $raceWriterSource = @'
$ErrorActionPreference = 'Stop'
. (Join-Path $args[0] 'AtomicFileWrite.ps1')
$target = $args[1]
$content = [System.IO.File]::ReadAllText($args[2], [System.Text.Encoding]::UTF8)
for ($i = 0; $i -lt 120; $i++) {
  Write-AtomicTextFile -Path $target -Content $content
  Start-Sleep -Milliseconds 1
}
'@
  [System.IO.File]::WriteAllText($raceWriterPath, $raceWriterSource, (New-Object System.Text.UTF8Encoding($true)))
  $raceWriter = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $raceWriterPath + '"'), ('"' + $projectRoot + '"'), ('"' + $racePath + '"'), ('"' + $raceSeedPath + '"')) -PassThru -WindowStyle Hidden
  $raceReads = 0
  $raceNulls = 0
  $raceDeadline = (Get-Date).AddSeconds(20)
  while (-not $raceWriter.HasExited -and (Get-Date) -lt $raceDeadline) {
    # 直接走看门狗使用的健康检查路径，确保原子替换期间不会误报“缺失/损坏/不健康”。
    $raceHealth = Get-TrayHostHealthCheck -ReadyPath $racePath -NowUtc ([DateTime]::UtcNow)
    $raceReads++
    if (-not [bool]$raceHealth.Healthy -or $null -eq $raceHealth.Record -or [int]$raceHealth.Record.Pid -ne $PID) { $raceNulls++ }
  }
  if (-not $raceWriter.HasExited) {
    try { Stop-Process -Id $raceWriter.Id -Force -ErrorAction SilentlyContinue } catch { }
    $raceNulls++
  }
  $finalRaceHealth = Get-TrayHostHealthCheck -ReadyPath $racePath -NowUtc ([DateTime]::UtcNow)
  if (-not [bool]$finalRaceHealth.Healthy -or $null -eq $finalRaceHealth.Record -or [int]$finalRaceHealth.Record.Pid -ne $PID) { $raceNulls++ }
  Assert-True ($raceReads -gt 0) '并发替换期间应完成至少一次心跳读取'
  Assert-True ($raceNulls -eq 0) ('并发原子替换期间共享读取不应失败或无解析结果（读取 ' + $raceReads + ' 次，失败 ' + $raceNulls + ' 次）')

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
  Assert-True ($workerSource.Contains('Get-TrayHostHealthCheck -ReadyPath $TrayHostReadyPath')) 'worker 应获取带原因的托盘健康检查结果'
  Assert-True ($workerSource.Contains('Test-TrayHostUnhealthyConfirmed')) 'worker 应连续确认失联后再重建托盘'
  Assert-True ($workerSource.Contains('$TrayHealthFailureThreshold = 3')) 'worker 失去响应确认阈值为连续 3 次'
  Assert-True ($workerSource.Contains('$TrayHealthConfirmSeconds = 10')) 'worker 失去响应确认持续时间为 10 秒'
  Assert-True ($workerSource.Contains('Stop-StalePowerSavingTrayHost -ReadyPath $TrayHostReadyPath')) 'worker 应清理失联残留托盘宿主'
  Assert-True (-not ($workerSource -match '(?m)^\s*\$stateFileExists\s*=\s*Test-Path')) 'worker 不应在读取状态前先做存在性预检查'
  Assert-True (-not ($workerSource -match '(?m)^\s*\$existingFileExists\s*=\s*Test-Path')) 'worker 启动时不应在读取状态前先做存在性预检查'
  $launchSource = [System.IO.File]::ReadAllText((Join-Path $projectRoot 'UiLauncher.ps1'), [System.Text.Encoding]::UTF8)
  Assert-True ($launchSource.Contains('Read-SharedTextFile -Path $Path')) 'ready 记录应使用允许并发原子替换的共享读取'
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