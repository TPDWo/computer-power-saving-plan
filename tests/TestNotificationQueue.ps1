# 测试通知队列与熔断.ps1
# 使用临时目录和模拟通知函数，验证通知队列、托盘消费、Toast 熔断与静默降级。

$ErrorActionPreference = 'Stop'
$projectDir = Split-Path -Parent $PSScriptRoot
$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ('BatterySaverNotificationTest_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
$env:POWER_SAVING_PLAN_DATA_ROOT = $tempDir
. (Join-Path $projectDir 'AtomicFileWrite.ps1')
. (Join-Path $projectDir 'Notifications.ps1')

# 测试专用：模拟托盘会话重启时重置 Toast 熔断状态。
function Reset-NotificationCircuit {
  $script:NotificationCircuitState.ToastOpen = $false
  $script:NotificationCircuitState.ToastFailureLogged = $false
  $script:NotificationCircuitState.ToastClearFailureLogged = $false
  $script:NotificationCircuitState.BalloonFailureLogged = $false
}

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

function Get-LogLineCount {
  param([string]$Path)
  if (-not (Test-Path -LiteralPath $Path)) { return 0 }
  return @(Get-Content -LiteralPath $Path -Encoding UTF8 -ErrorAction SilentlyContinue).Count
}

$script:mockToastCalls = 0
$script:mockClearToastCalls = 0
$script:mockBalloonCalls = 0
$script:mockToastShouldFail = $false
$script:mockBalloonShouldFail = $false
function Clear-SystemToastNotification {
  param([string]$LogPath = '')
  $script:mockClearToastCalls++
  return $true
}
function Show-SystemToastNotification {
  param([string]$Title, [string]$Message, [bool]$Silent = $false)
  $script:mockToastCalls++
  if ($script:mockToastShouldFail) { throw '模拟通知平台不可用' }
}
function Show-NotificationBalloon {
  param([string]$Title, [string]$Message, [object]$TrayIcon = $null)
  $script:mockBalloonCalls++
  if ($script:mockBalloonShouldFail) { throw '模拟气泡通知失败' }
}

try {
  $queueDir = Join-Path $tempDir 'notification-queue'
  $logPath = Join-Path $tempDir '测试日志.txt'

  # 1. 请求写入、读取与静默字段
  $sent = Send-NotificationRequest -Title '动态省电已开启' -Message '测试开启内容' -QueueDir $queueDir -LogPath $logPath
  Assert-True ($sent -eq $true) '通知请求写入成功'
  $files = @([System.IO.Directory]::GetFiles($queueDir, '*.json'))
  Assert-True ($files.Count -eq 1) '通知队列生成了一个请求文件'
  $raw = Get-Content -LiteralPath $files[0] -Raw -Encoding UTF8 | ConvertFrom-Json
  Assert-True ($raw.Title -eq '动态省电已开启' -and $raw.Message -eq '测试开启内容' -and $raw.Silent -eq $false) '通知请求内容与静默字段正确'
  Assert-True (-not [string]::IsNullOrWhiteSpace([string]$raw.ExpiresAtUtc)) '通知请求包含过期时间'

  [void](Send-NotificationRequest -Title '功耗设置已更新' -Message '静默内容' -Silent -QueueDir $queueDir -LogPath $logPath)
  $pending = @(Get-PendingNotificationRequests -QueueDir $queueDir)
  Assert-True ($pending.Count -eq 2) '可读取两个有效通知请求'
  $silentRequest = @($pending | Where-Object { $_.Title -eq '功耗设置已更新' })
  Assert-True ($silentRequest.Count -eq 1 -and $silentRequest[0].Silent -eq $true) '静默标记可正确读取'

  # 2. 过期请求和损坏请求会被清理
  [void](Send-NotificationRequest -Title '已过期通知' -Message '过期内容' -ExpireSeconds -5 -QueueDir $queueDir -LogPath $logPath)
  $badFile = Join-Path $queueDir '损坏请求.json'
  Set-Content -LiteralPath $badFile -Value '{bad json' -Encoding UTF8
  $pendingAfterCleanup = @(Get-PendingNotificationRequests -QueueDir $queueDir)
  Assert-True ($pendingAfterCleanup.Count -eq 2) '过期和损坏请求不会被返回'
  Assert-True (-not (Test-Path -LiteralPath $badFile)) '损坏请求文件已清理'
  $expiredRemaining = @([System.IO.Directory]::GetFiles($queueDir, '*.json') | Where-Object {
    try { (Get-Content -LiteralPath $_ -Raw -Encoding UTF8 | ConvertFrom-Json).Title -eq '已过期通知' } catch { $false }
  })
  Assert-True ($expiredRemaining.Count -eq 0) '过期请求文件已清理'

  # 3. 队列长度上限
  $capQueueDir = Join-Path $tempDir '队列上限'
  for ($i = 1; $i -le 25; $i++) {
    [void](Send-NotificationRequest -Title ('消息{0}' -f $i) -Message ('内容{0}' -f $i) -QueueDir $capQueueDir -LogPath $logPath)
  }
  $capFiles = @([System.IO.Directory]::GetFiles($capQueueDir, '*.json'))
  Assert-True ($capFiles.Count -eq 20) '通知队列最多保留 20 条请求'
  $capPending = @(Get-PendingNotificationRequests -QueueDir $capQueueDir)
  Assert-True ($capPending.Count -eq 20) '队列上限内请求均有效'
  Assert-True (@($capPending | Where-Object { $_.Title -eq '消息25' }).Count -eq 1) '队列上限保留最新请求'
  Assert-True (@($capPending | Where-Object { $_.Title -eq '消息1' }).Count -eq 0) '队列上限移除最旧请求'

  # 4. 队列目录不可用时发送不抛异常
  $blockedQueue = Join-Path $tempDir '阻塞队列'
  Set-Content -LiteralPath $blockedQueue -Value 'block' -Encoding UTF8
  $blockedResult = $true
  try {
    $blockedResult = Send-NotificationRequest -Title '阻塞测试' -Message '内容' -QueueDir $blockedQueue -LogPath $logPath
  }
  catch { $blockedResult = $true }
  Assert-True ($blockedResult -eq $false) '队列目录不可用时发送返回失败且不抛异常'
  Assert-True ((Get-Content -LiteralPath $blockedQueue -Raw -Encoding UTF8).Trim() -eq 'block') '队列目录不可用时不会覆盖同名文件'

  # 5. 清空队列
  Clear-NotificationQueue -QueueDir $capQueueDir
  Assert-True (@([System.IO.Directory]::GetFiles($capQueueDir)).Count -eq 0) '清空通知队列会删除全部请求文件'

  # 6. Toast 熔断：首次失败只记一次，后续非静默走气泡，静默跳过
  $circuitLog = Join-Path $tempDir '熔断日志.txt'
  Reset-NotificationCircuit
  $script:mockToastCalls = 0
  $script:mockClearToastCalls = 0
  $script:mockBalloonCalls = 0
  $script:mockToastShouldFail = $true
  $script:mockBalloonShouldFail = $false
  $first = Show-NotificationNow -Title '测试1' -Message '内容1' -Silent $false -LogPath $circuitLog
  Assert-True ($first -eq $true) 'Toast 失败后非静默通知改用气泡成功'
  Assert-True ($script:mockToastCalls -eq 1 -and $script:mockBalloonCalls -eq 1) '首次失败只尝试一次 Toast 并切换气泡'
  Assert-True ($script:mockClearToastCalls -eq 1) 'Toast 失败时尝试清除同标识旧通知'
  Assert-True ((Get-LogLineCount -Path $circuitLog) -eq 1) 'Toast 首次失败只记录一次日志'
  $second = Show-NotificationNow -Title '测试2' -Message '内容2' -Silent $false -LogPath $circuitLog
  Assert-True ($second -eq $true) '熔断后非静默通知继续使用气泡'
  Assert-True ($script:mockToastCalls -eq 1 -and $script:mockBalloonCalls -eq 2) '熔断后不再重复尝试 Toast'
  Assert-True ($script:mockClearToastCalls -eq 1) '熔断后不重复尝试清除旧通知'
  Assert-True ((Get-LogLineCount -Path $circuitLog) -eq 1) '熔断后不重复写失败日志'
  $silentResult = Show-NotificationNow -Title '静默' -Message '静默内容' -Silent $true -LogPath $circuitLog
  Assert-True ($silentResult -eq $false -and $script:mockBalloonCalls -eq 2) '熔断后静默通知不会弹出气泡'
  Assert-True ((Get-LogLineCount -Path $circuitLog) -eq 1) '熔断后静默通知不增加日志'

  # 7. 静默通知首次就遇 Toast 失败时，不弹气泡且只记一次
  $circuitLog2 = Join-Path $tempDir '熔断日志2.txt'
  Reset-NotificationCircuit
  $script:mockToastCalls = 0
  $script:mockClearToastCalls = 0
  $script:mockBalloonCalls = 0
  $silentFirst = Show-NotificationNow -Title '静默1' -Message '内容' -Silent $true -LogPath $circuitLog2
  Assert-True ($script:mockClearToastCalls -eq 1) '静默 Toast 失败时也清除旧通知'
  Assert-True ($silentFirst -eq $false -and $script:mockToastCalls -eq 1 -and $script:mockBalloonCalls -eq 0) '静默通知 Toast 失败时不会降级为气泡'
  $afterSilent = Show-NotificationNow -Title '非静默' -Message '内容' -Silent $false -LogPath $circuitLog2
  Assert-True ($afterSilent -eq $true -and $script:mockToastCalls -eq 1 -and $script:mockBalloonCalls -eq 1) '静默失败触发熔断后非静默改用气泡'
  Assert-True ((Get-LogLineCount -Path $circuitLog2) -eq 1) '静默失败与非静默兜底合计只记录一次 Toast 失败'

  # 8. 气泡也失败时每个托盘会话只记录一次
  $circuitLog3 = Join-Path $tempDir '熔断日志3.txt'
  Reset-NotificationCircuit
  $script:mockToastCalls = 0
  $script:mockBalloonCalls = 0
  $script:mockToastShouldFail = $true
  $script:mockBalloonShouldFail = $true
  $fail1 = Show-NotificationNow -Title '失败1' -Message '内容' -Silent $false -LogPath $circuitLog3
  $fail2 = Show-NotificationNow -Title '失败2' -Message '内容' -Silent $false -LogPath $circuitLog3
  Assert-True ($fail1 -eq $false -and $fail2 -eq $false) 'Toast 与气泡均失败时通知返回失败且不抛异常'
  Assert-True ($script:mockToastCalls -eq 1 -and $script:mockBalloonCalls -eq 2) '气泡失败后仍不再重复尝试 Toast'
  Assert-True ((Get-LogLineCount -Path $circuitLog3) -eq 2) 'Toast 与气泡失败各只记录一次日志'

  # 9. 重新开始托盘会话后恢复尝试 Toast
  $script:mockToastShouldFail = $false
  $script:mockBalloonShouldFail = $false
  Reset-NotificationCircuit
  $script:mockToastCalls = 0
  $script:mockBalloonCalls = 0
  $okToast = Show-NotificationNow -Title '恢复' -Message '内容' -Silent $false -LogPath $circuitLog3
  Assert-True ($okToast -eq $true -and $script:mockToastCalls -eq 1 -and $script:mockBalloonCalls -eq 0) '重置熔断后重新尝试 Toast 并成功'

  # 10. 托盘队列消费与每轮上限
  $invokeQueueDir = Join-Path $tempDir '托盘消费队列'
  Reset-NotificationCircuit
  $script:mockToastShouldFail = $false
  $script:mockToastCalls = 0
  [void](Send-NotificationRequest -Title '队列1' -Message '内容1' -QueueDir $invokeQueueDir -LogPath $logPath)
  [void](Send-NotificationRequest -Title '队列2' -Message '内容2' -Silent -QueueDir $invokeQueueDir -LogPath $logPath)
  [void](Send-NotificationRequest -Title '队列3' -Message '内容3' -QueueDir $invokeQueueDir -LogPath $logPath)
  $firstBatch = Invoke-NotificationQueue -TrayIcon $null -QueueDir $invokeQueueDir -MaxPerTick 2 -LogPath $logPath
  Assert-True ($firstBatch -eq 2) '托盘每轮最多处理指定数量的通知请求'
  Assert-True (@([System.IO.Directory]::GetFiles($invokeQueueDir, '*.json')).Count -eq 1) '托盘处理后删除已消费请求'
  $secondBatch = Invoke-NotificationQueue -TrayIcon $null -QueueDir $invokeQueueDir -MaxPerTick 2 -LogPath $logPath
  Assert-True ($secondBatch -eq 1 -and @([System.IO.Directory]::GetFiles($invokeQueueDir, '*.json')).Count -eq 0) '托盘后续轮次处理剩余请求'
  Assert-True ($script:mockToastCalls -eq 3) '托盘消费三条请求均调用通知展示'
  [void](Send-NotificationRequest -Title '过期队列' -Message '内容' -ExpireSeconds -1 -QueueDir $invokeQueueDir -LogPath $logPath)
  $expiredBatch = Invoke-NotificationQueue -TrayIcon $null -QueueDir $invokeQueueDir -MaxPerTick 2 -LogPath $logPath
  Assert-True ($expiredBatch -eq 0 -and @([System.IO.Directory]::GetFiles($invokeQueueDir, '*.json')).Count -eq 0) '托盘跳过并清理过期请求'

  # 11. worker 运行状态更新不产生周期通知请求
  $workerQueueDir = Join-Path $tempDir 'worker通知队列'
  New-Item -ItemType Directory -Path $workerQueueDir -Force | Out-Null
  $null = . (Join-Path $projectDir 'PowerSavingWorker.ps1')
  $StatusPath = Join-Path $tempDir 'current-status.txt'
  $LogDir = Join-Path $tempDir 'worker日志'
  $LogPath = Join-Path $LogDir 'power-saving.log'
  $OldLogPath = Join-Path $LogDir 'power-saving.old.log'
  $NotificationQueueDir = $workerQueueDir
  $reading = [pscustomobject]@{ DischargeWatts = 16.2; RemainingWh = 38.5; ChargePercent = 72; CpuLoad = 28 }
  Write-RunningStatus -Reading $reading -AverageWatts 16.2 -TargetWatts 15.5 -Cap 18 -AutoAdjust $true -CurrentMax 45
  Assert-True ((Get-Content -LiteralPath $StatusPath -Raw -Encoding UTF8) -match '状态：运行中') '运行状态更新仍会写入状态文本'
  Assert-True (@([System.IO.Directory]::GetFiles($workerQueueDir, '*.json')).Count -eq 0) '每 10 秒运行状态更新不会产生周期通知请求'
  Assert-True ($null -eq (Get-Command -Name 'Show-Notification' -CommandType Function -ErrorAction SilentlyContinue)) 'worker 不再保留旧的同步 Show-Notification 函数'
}
finally {
  if (Test-Path -LiteralPath $tempDir) {
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
  }
}

if ($script:testFailures.Count -gt 0) {
  throw ("通知队列与熔断测试失败：" + ($script:testFailures -join '；'))
}
Write-Output '通知队列与熔断测试全部通过：请求队列、过期损坏清理、队列上限、写入失败容错、静默语义、Toast 熔断、气泡兜底及周期状态不通知。'