# TestTrayHostStartup.ps1
# 启动真实托盘宿主进程（探针模式不显示窗口和托盘图标），验证启动不崩溃、
# 心跳持续刷新、启动显示请求被消费，并静态检查生产脚本不把 -and/-or 误写成命令参数。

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

function ConvertTo-UtcDateTime {
  param([object]$Value)
  if ($null -eq $Value) { return $null }
  try {
    if ($Value -is [DateTime]) { return ([DateTime]$Value).ToUniversalTime() }
    $parsed = [DateTime]::MinValue
    $text = [string]$Value
    if ([DateTime]::TryParse($text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) {
      return $parsed.ToUniversalTime()
    }
  }
  catch { }
  return $null
}

function Read-JsonFile {
  param([string]$Path)
  try {
    if (Test-Path -LiteralPath $Path) {
      return ([System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json)
    }
  }
  catch { }
  return $null
}

# 1. 静态检查：生产脚本不得把逻辑运算符 -and/-or 解析为命令参数。
$operatorParamHits = New-Object 'System.Collections.Generic.List[string]'
foreach ($productionScript in @(Get-ChildItem -LiteralPath $projectRoot -Filter '*.ps1' -File)) {
  $tokens = $null
  $parseErrors = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseFile($productionScript.FullName, [ref]$tokens, [ref]$parseErrors)
  $badParameters = $ast.FindAll({
      param($node)
      ($node -is [System.Management.Automation.Language.CommandParameterAst]) -and
        (($node.ParameterName -eq 'and') -or ($node.ParameterName -eq 'or'))
    }, $true)
  foreach ($badParameter in @($badParameters)) {
    [void]$operatorParamHits.Add($productionScript.Name + ':' + $badParameter.Extent.StartLineNumber + ' -' + $badParameter.ParameterName)
  }
}
Assert-True ($operatorParamHits.Count -eq 0) ('生产脚本不得把 -and/-or 误写成命令参数' + $(if ($operatorParamHits.Count -gt 0) { '：' + ($operatorParamHits -join '；') } else { '' }))

# 2. 真实启动托盘宿主探针：验证启动、心跳、显示请求消费与持续存活。
$tempDir = Join-Path $env:TEMP ('PowerSavingPlanTrayStartupTest_' + [guid]::NewGuid().ToString('N'))
$oldDataRoot = $env:POWER_SAVING_PLAN_DATA_ROOT
$hostProcess = $null
try {
  New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
  $env:POWER_SAVING_PLAN_DATA_ROOT = $tempDir
  $statePath = Join-Path $tempDir 'state.json'
  $signalPath = Join-Path $tempDir 'show-power-window.request'
  $readyPath = Join-Path $tempDir 'ui-host.ready'
  $logPath = Join-Path $tempDir 'logs\power-saving.log'

  $currentProcess = Get-Process -Id $PID
  $nowUtc = [DateTime]::UtcNow
  $state = [ordered]@{
    OriginalSchemeGuid = '587d380f-60e4-8729-8b42-b40f65eae0ff'
    SaverSchemeGuid = '2138532b-95ff-4f70-a1b0-a3f6c6c47f7b'
    CurrentMax = 60
    TargetWatts = 18
    MaximumTargetWatts = 18
    AutoAdjust = $true
    WorkerPid = $PID
    WorkerInstanceId = 'tray-startup-smoke'
    WorkerStartTimeUtc = $currentProcess.StartTime.ToUniversalTime().ToString('o')
    HeartbeatUtc = $nowUtc.ToString('o')
    AppliedConfigSchemaVersion = 2
    AppliedConfigRevision = 1
    ConfigApplyError = ''
    ConfigApplyErrorRevision = 0
  }
  [System.IO.File]::WriteAllText($statePath, ($state | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
  [System.IO.File]::WriteAllText($signalPath, 'show', (New-Object System.Text.UTF8Encoding($false)))

  $stdoutPath = Join-Path $tempDir 'stdout.txt'
  $stderrPath = Join-Path $tempDir 'stderr.txt'
  $arguments = '-NoProfile -STA -ExecutionPolicy Bypass -File "' + $scriptPath + '" -TrayHost -TrayStartupProbe -UiLaunchRequested'
  $hostProcess = Start-Process -FilePath $powerShellPath -ArgumentList $arguments -PassThru -WindowStyle Hidden -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
  $childPid = [int]$hostProcess.Id

  $readyDeadline = (Get-Date).AddSeconds(8)
  $initialReady = $null
  while ((Get-Date) -lt $readyDeadline) {
    $initialReady = Read-JsonFile -Path $readyPath
    if ($null -ne $initialReady -and [int]$initialReady.Pid -eq $childPid) { break }
    if ($hostProcess.HasExited) { break }
    Start-Sleep -Milliseconds 80
  }
  Assert-True ($null -ne $initialReady -and [int]$initialReady.Pid -eq $childPid) ('托盘宿主应写出自身 ready 记录，期望 PID=' + $childPid)
  $initialHeartbeat = if ($null -ne $initialReady) { ConvertTo-UtcDateTime -Value $initialReady.HeartbeatUtc } else { $null }
  $hostAliveAfterReady = $null -ne (Get-Process -Id $childPid -ErrorAction SilentlyContinue)
  Assert-True $hostAliveAfterReady '托盘宿主写完 ready 后应继续存活，不得立即退出'
  Assert-True (-not (Test-Path -LiteralPath $signalPath)) '启动显示请求应被托盘宿主消费并删除'

  $heartbeatUpdated = $false
  $updatedReady = $initialReady
  if ($null -ne $initialHeartbeat) {
    $heartbeatDeadline = (Get-Date).AddSeconds(8)
    while ((Get-Date) -lt $heartbeatDeadline) {
      if ($hostProcess.HasExited -or $null -eq (Get-Process -Id $childPid -ErrorAction SilentlyContinue)) { break }
      $latestReady = Read-JsonFile -Path $readyPath
      if ($null -ne $latestReady -and [int]$latestReady.Pid -eq $childPid) {
        $latestHeartbeat = ConvertTo-UtcDateTime -Value $latestReady.HeartbeatUtc
        if ($null -ne $latestHeartbeat -and $latestHeartbeat -gt $initialHeartbeat.AddMilliseconds(500)) {
          $updatedReady = $latestReady
          $heartbeatUpdated = $true
          break
        }
      }
      Start-Sleep -Milliseconds 150
    }
  }
  Assert-True $heartbeatUpdated '托盘宿主运行中心跳应持续刷新'

  if ($heartbeatUpdated) {
    $latestHeartbeatUtc = ConvertTo-UtcDateTime -Value $updatedReady.HeartbeatUtc
    $ageSeconds = ([DateTime]::UtcNow - $latestHeartbeatUtc).TotalSeconds
    Assert-True ($ageSeconds -ge -5 -and $ageSeconds -le 5) ('刷新后的心跳时间应保持新鲜，实际偏差=' + [math]::Round($ageSeconds, 2) + 's')
    Start-Sleep -Milliseconds 600
    Assert-True ($null -ne (Get-Process -Id $childPid -ErrorAction SilentlyContinue)) '消息循环运行后托盘宿主应持续存活'
  }

  $logText = if (Test-Path -LiteralPath $logPath) { [System.IO.File]::ReadAllText($logPath, [System.Text.Encoding]::UTF8) } else { '' }
  Assert-True ($logText.Contains('托盘宿主已就绪 PID=' + $childPid)) '日志应记录托盘宿主已就绪'
  Assert-True ($logText.Contains('托盘启动探针已消费显示请求 PID=' + $childPid)) '日志应记录启动探针消费显示请求'
  Assert-True (-not $logText.Contains('托盘宿主退出')) '托盘宿主不应在启动阶段主动退出'

  # 子进程存活时 Start-Process 重定向文件仍被占用，先结束探针再读取 stderr。
  if ($null -ne $hostProcess -and -not $hostProcess.HasExited) {
    Stop-Process -Id $childPid -Force -ErrorAction SilentlyContinue
    [void]$hostProcess.WaitForExit(3000)
  }
  $stderrText = if (Test-Path -LiteralPath $stderrPath) { [System.IO.File]::ReadAllText($stderrPath, [System.Text.Encoding]::UTF8) } else { '' }
  $stderrMessage = '托盘宿主 stderr 应为空'
  if (-not [string]::IsNullOrWhiteSpace($stderrText)) { $stderrMessage += '，实际：' + $stderrText.Trim() }
  Assert-True ([string]::IsNullOrWhiteSpace($stderrText)) $stderrMessage
}
finally {
  if ($null -ne $hostProcess) {
    try {
      if (-not $hostProcess.HasExited) {
        Stop-Process -Id $hostProcess.Id -Force -ErrorAction SilentlyContinue
        [void]$hostProcess.WaitForExit(3000)
      }
    }
    catch { }
  }
  if ($null -eq $oldDataRoot) { Remove-Item Env:POWER_SAVING_PLAN_DATA_ROOT -ErrorAction SilentlyContinue }
  else { $env:POWER_SAVING_PLAN_DATA_ROOT = $oldDataRoot }
  if (Test-Path -LiteralPath $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
}

if ($script:testFailures.Count -gt 0) {
  Write-Output ('托盘宿主启动测试失败：' + $script:testFailures.Count + ' 项。')
  exit 1
}
Write-Output '托盘宿主启动测试通过。'
exit 0