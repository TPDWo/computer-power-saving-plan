# TestWorkerStopRequest.ps1
# 验证托盘“关闭程序”使用的停止请求 helper：只对确认存活的后台 worker 写停止标记。

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $projectRoot 'AtomicFileWrite.ps1')
. (Join-Path $projectRoot 'SettingsValidation.ps1')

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

$tempDir = Join-Path $env:TEMP ('PowerSavingPlanStopRequestTest_' + [guid]::NewGuid().ToString('N'))
try {
  New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
  $statePath = Join-Path $tempDir 'state.json'
  $stopPath = Join-Path $tempDir 'request\stop-power-saving.request'
  $now = [DateTime]::UtcNow
  $current = Get-Process -Id $PID
  $aliveState = [ordered]@{
    WorkerPid = $PID
    WorkerInstanceId = 'stop-request-test'
    WorkerStartTimeUtc = $current.StartTime.ToUniversalTime().ToString('o')
    HeartbeatUtc = $now.ToString('o')
  }
  [System.IO.File]::WriteAllText($statePath, ($aliveState | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($true)))

  $requested = Request-PowerSavingWorkerStop -StatePath $statePath -StopPath $stopPath -NowUtc $now
  Assert-True ([bool]$requested) '存活 worker 应接受停止请求'
  Assert-True ([System.IO.File]::Exists($stopPath)) '停止请求文件已创建'
  Assert-True ([System.IO.File]::ReadAllText($stopPath, [System.Text.Encoding]::UTF8).Trim() -eq 'stop') '停止请求内容为 stop'

  Remove-Item -LiteralPath $stopPath -Force
  $staleState = [ordered]@{
    WorkerPid = $PID
    WorkerInstanceId = 'stop-request-test'
    WorkerStartTimeUtc = $current.StartTime.ToUniversalTime().ToString('o')
    HeartbeatUtc = $now.AddSeconds(-60).ToString('o')
  }
  [System.IO.File]::WriteAllText($statePath, ($staleState | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($true)))
  $requested = Request-PowerSavingWorkerStop -StatePath $statePath -StopPath $stopPath -NowUtc $now
  Assert-True (-not [bool]$requested) '心跳过期的 worker 不应接受停止请求'
  Assert-True (-not [System.IO.File]::Exists($stopPath)) '心跳过期时不留下停止请求'

  # 提权 worker 的进程启动时间在普通权限托盘侧可能无法读取；心跳新鲜且 PID 仍是 PowerShell 时应仍允许写停止请求。
  $permissionFallbackState = [ordered]@{
    WorkerPid = $PID
    WorkerInstanceId = 'stop-request-permission-fallback'
    WorkerStartTimeUtc = $now.AddHours(1).ToString('o')
    HeartbeatUtc = $now.AddSeconds(-2).ToString('o')
  }
  [System.IO.File]::WriteAllText($statePath, ($permissionFallbackState | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($true)))
  $requested = Request-PowerSavingWorkerStop -StatePath $statePath -StopPath $stopPath -NowUtc $now
  Assert-True ([bool]$requested) '启动时间无法校验但心跳新鲜时应接受停止请求'
  Assert-True ([System.IO.File]::Exists($stopPath)) '权限兼容路径仍写入停止请求文件'
  Remove-Item -LiteralPath $stopPath -Force

  [System.IO.File]::WriteAllText($statePath, '{ 不是合法 JSON', (New-Object System.Text.UTF8Encoding($true)))
  $requested = Request-PowerSavingWorkerStop -StatePath $statePath -StopPath $stopPath -NowUtc $now
  Assert-True (-not [bool]$requested) '损坏的状态文件不应触发停止请求'
  Assert-True (-not [System.IO.File]::Exists($stopPath)) '损坏状态不留下停止请求'

  Remove-Item -LiteralPath $statePath -Force
  $requested = Request-PowerSavingWorkerStop -StatePath $statePath -StopPath $stopPath -NowUtc $now
  Assert-True (-not [bool]$requested) '状态文件不存在时不应触发停止请求'
  Assert-True (-not [System.IO.File]::Exists($stopPath)) '无状态文件不留下停止请求'
}
finally {
  Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:testFailures.Count -gt 0) {
  Write-Output ('失败：' + $script:testFailures.Count + ' 项')
  exit 1
}
Write-Output '全部停止请求测试通过。'
exit 0