$ErrorActionPreference = 'Stop'
$projectDir = Split-Path -Parent $PSScriptRoot
$tempDir = Join-Path $env:TEMP ('BatterySaverSingletonTest_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
$env:POWER_SAVING_PLAN_DATA_ROOT = $tempDir
. (Join-Path $projectDir 'ProcessMutex.ps1')
$null = . (Join-Path $projectDir 'PowerSavingWorker.ps1')

$script:testFailures = New-Object 'System.Collections.Generic.List[string]'
$childProcesses = New-Object 'System.Collections.Generic.List[object]'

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

function Stop-TestChild {
  param([object]$Process)
  if ($null -ne $Process) {
    try {
      $Process.Refresh()
      if (-not $Process.HasExited) { Stop-Process -Id $Process.Id -Force -ErrorAction SilentlyContinue }
    }
    catch { }
  }
}

try {
  $psExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
  $mutexHelper = Join-Path $projectDir 'ProcessMutex.ps1'

  # 1. 跨进程互斥锁：占用、超时、异常退出后接管
  $holdScript = Join-Path $tempDir 'hold_mutex.ps1'
  $holdContent = @'
param([string]$HelperPath, [string]$MutexName, [string]$FlagPath)
. $HelperPath
$h = Enter-NamedMutex -Name $MutexName -TimeoutSeconds 2
if ($null -eq $h) { exit 2 }
Set-Content -LiteralPath $FlagPath -Value ([string]$PID) -Encoding ASCII
Start-Sleep -Seconds 60
Exit-NamedMutex $h
'@
  Set-Content -LiteralPath $holdScript -Value $holdContent -Encoding UTF8
  $testMutexName = 'Local\PowerSavingPlan.Test_' + [guid]::NewGuid().ToString('N')
  $flagPath = Join-Path $tempDir 'mutex_locked.flag'
  $holder = Start-Process -FilePath $psExe -WindowStyle Hidden -PassThru -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$holdScript`" -HelperPath `"$mutexHelper`" -MutexName `"$testMutexName`" -FlagPath `"$flagPath`""
  $childProcesses.Add($holder)
  $waitDeadline = (Get-Date).AddSeconds(8)
  while (-not (Test-Path -LiteralPath $flagPath) -and (Get-Date) -lt $waitDeadline) { Start-Sleep -Milliseconds 100 }
  Assert-True (Test-Path -LiteralPath $flagPath) '互斥锁测试子进程已成功获取锁'
  Assert-True ((Test-NamedMutexHeld -Name $testMutexName) -eq $true) '另一进程可检测到互斥锁被占用'
  $blocked = Enter-NamedMutex -Name $testMutexName -TimeoutSeconds 1
  Assert-True ($null -eq $blocked) '互斥锁被占用时等待超时返回失败'
  $observer = [System.Threading.Mutex]::OpenExisting($testMutexName)
  Stop-TestChild $holder
  $exitWait = (Get-Date).AddSeconds(3)
  while (-not $holder.HasExited -and (Get-Date) -lt $exitWait) { Start-Sleep -Milliseconds 100 }
  $recovered = Enter-NamedMutex -Name $testMutexName -TimeoutSeconds 2
  Assert-True ($null -ne $recovered -and $recovered.Abandoned) '持有进程异常退出后可接管 abandoned 互斥锁'
  Exit-NamedMutex $recovered
  $observer.Dispose()

  # 2. worker 身份与心跳分级
  $sleeper = Start-Process -FilePath $psExe -WindowStyle Hidden -PassThru -ArgumentList '-NoProfile -Command "Start-Sleep -Seconds 60"'
  $childProcesses.Add($sleeper)
  Start-Sleep -Milliseconds 600
  $sleeper.Refresh()
  $startUtc = $sleeper.StartTime.ToUniversalTime()
  $nowUtc = [DateTime]::UtcNow
  $baseState = [pscustomobject]@{
    OriginalSchemeGuid = '00000000-0000-0000-0000-000000000001'
    SaverSchemeGuid = '00000000-0000-0000-0000-000000000002'
    CurrentMax = 60
    TargetWatts = 16.0
    MaximumTargetWatts = 18.0
    AutoAdjust = $true
    WorkerInstanceId = 'test-instance'
    WorkerPid = $sleeper.Id
    WorkerStartTimeUtc = $startUtc.ToString('o')
    HeartbeatUtc = $nowUtc.ToString('o')
    StartedAt = $sleeper.StartTime.ToString('yyyy-MM-dd HH:mm:ss')
  }

  Assert-True ((Get-WorkerHealth -State $baseState) -eq 'RunningHealthy') '匹配 PID/启动时间且心跳新鲜时判定为 RunningHealthy'
  Assert-True (Test-WorkerIdentityMatches -State $baseState) '健康实例身份匹配'

  $staleState = $baseState | ConvertTo-Json | ConvertFrom-Json
  $staleState.HeartbeatUtc = $nowUtc.AddSeconds(-31).ToString('o')
  Assert-True ((Get-WorkerHealth -State $staleState) -eq 'RunningStale') '心跳超过30秒时判定为 RunningStale'
  Assert-True (Test-WorkerIdentityMatches -State $staleState) '心跳超时但身份匹配时仍允许确认为自己的worker'

  $wrongStartState = $baseState | ConvertTo-Json | ConvertFrom-Json
  $wrongStartState.WorkerStartTimeUtc = $startUtc.AddSeconds(-5).ToString('o')
  Assert-True ((Get-WorkerHealth -State $wrongStartState) -eq 'Stopped') '启动时间不匹配（PID复用）判定为 Stopped'
  Assert-True (-not (Test-WorkerIdentityMatches -State $wrongStartState)) 'PID复用不视为可强杀的worker'

  $legacyState = [pscustomobject]@{
    OriginalSchemeGuid = '00000000-0000-0000-0000-000000000001'
    SaverSchemeGuid = '00000000-0000-0000-0000-000000000002'
    WorkerPid = $sleeper.Id
    StartedAt = $sleeper.StartTime.ToString('yyyy-MM-dd HH:mm:ss')
  }
  Assert-True ((Get-WorkerHealth -State $legacyState) -eq 'Legacy') '旧状态且 StartedAt 与进程启动时间匹配时判定为 Legacy'
  Assert-True (Test-WorkerIdentityMatches -State $legacyState) '可验证身份的旧版worker允许正常停止'

  $legacyDelayed = $legacyState | ConvertTo-Json | ConvertFrom-Json
  $legacyDelayed.StartedAt = $sleeper.StartTime.AddSeconds(4).ToString('yyyy-MM-dd HH:mm:ss')
  Assert-True ((Get-WorkerHealth -State $legacyDelayed) -eq 'Legacy') '旧状态 StartedAt 晚于进程启动几秒仍可识别为 Legacy'

  $legacyWrong = $legacyState | ConvertTo-Json | ConvertFrom-Json
  $legacyWrong.StartedAt = $sleeper.StartTime.AddSeconds(-5).ToString('yyyy-MM-dd HH:mm:ss')
  Assert-True ((Get-WorkerHealth -State $legacyWrong) -eq 'Stopped') '旧状态启动时间不匹配时判定为 Stopped'

  $missingState = $baseState | ConvertTo-Json | ConvertFrom-Json
  $missingState.WorkerPid = 2147483647
  Assert-True ((Get-WorkerHealth -State $missingState) -eq 'Stopped') '不存在的 PID 判定为 Stopped'
  Assert-True ((Get-WorkerHealth -State $null) -eq 'Stopped') '无状态判定为 Stopped'
  Stop-TestChild $sleeper

  # 3. 状态原子写入与读取（临时目录，不触碰正式状态）
  $StatePath = Join-Path $tempDir 'state.json'
  Save-State -State $baseState
  $readBack = Read-State
  Assert-True ($null -ne $readBack -and $readBack.WorkerInstanceId -eq 'test-instance') '临时状态文件可正常读取'
  $updatedState = $baseState | ConvertTo-Json | ConvertFrom-Json
  $updatedState.HeartbeatUtc = $nowUtc.AddSeconds(5).ToString('o')
  Save-State -State $updatedState
  $readBackAgain = Read-State
  Assert-True ($null -ne $readBackAgain -and $readBackAgain.HeartbeatUtc -eq $updatedState.HeartbeatUtc) '覆盖写入后读取内容正确'
  $tempFiles = @(Get-ChildItem -LiteralPath $tempDir -Filter 'state.json.tmp.*' -ErrorAction SilentlyContinue)
  Assert-True ($tempFiles.Count -eq 0) '原子替换后没有遗留临时状态文件'
  Remove-Item -LiteralPath $StatePath -Force -ErrorAction SilentlyContinue
  Assert-True ($null -eq (Read-State)) '状态文件不存在时读取返回空'
  Save-State -State $baseState
  Assert-True ((Test-Path -LiteralPath $StatePath)) '状态文件不存在时可通过移动方式重新写入'
}
finally {
  foreach ($proc in $childProcesses) { Stop-TestChild $proc }
  Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:testFailures.Count -gt 0) {
  throw "单实例并发测试失败 $($script:testFailures.Count) 项。"
}
Write-Output '单实例并发测试全部通过：互斥锁占用/超时/异常接管、worker身份心跳分级、旧状态兼容、状态原子读写。'