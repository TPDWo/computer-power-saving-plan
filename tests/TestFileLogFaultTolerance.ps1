# 测试文件写入与日志容错.ps1
# 使用临时目录与模拟电源方案，验证原子写入、日志降级、状态写入容错和恢复不被日志故障阻断。

$ErrorActionPreference = 'Stop'
$projectDir = Split-Path -Parent $PSScriptRoot
$tempDir = Join-Path $env:TEMP ('BatterySaverFileLogTest_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
$env:POWER_SAVING_PLAN_DATA_ROOT = $tempDir
$null = . (Join-Path $projectDir 'PowerSavingWorker.ps1')
$isWindowsHost = ($env:OS -eq 'Windows_NT')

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

function Get-TempFileCount {
  param([string]$Directory, [string]$Pattern)
  return @(Get-ChildItem -LiteralPath $Directory -Filter $Pattern -Force -ErrorAction SilentlyContinue).Count
}

try {
  # 1. 原子文本文件：新建、覆盖、JSON 写入，且无临时文件残留
  $atomicTextPath = Join-Path $tempDir '原子文本.txt'
  Write-AtomicTextFile -Path $atomicTextPath -Content '第一版'
  Assert-True ((Get-Content -LiteralPath $atomicTextPath -Raw -Encoding UTF8).Trim() -eq '第一版') '原子文本文件首次写入内容正确'
  Write-AtomicTextFile -Path $atomicTextPath -Content '第二版'
  Assert-True ((Get-Content -LiteralPath $atomicTextPath -Raw -Encoding UTF8).Trim() -eq '第二版') '原子文本文件覆盖写入内容正确'
  Assert-True ((Get-TempFileCount -Directory $tempDir -Pattern '*.tmp.*') -eq 0) '原子文本写入后没有临时文件残留'

  $atomicJsonPath = Join-Path $tempDir '原子数据.json'
  $obj = [pscustomobject]@{ MaximumTargetWatts = 18.5; AutoAdjust = $true; Note = '中文内容' }
  Write-AtomicJsonFile -Path $atomicJsonPath -Object $obj
  $parsedObj = Get-Content -LiteralPath $atomicJsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
  Assert-True (([double]$parsedObj.MaximumTargetWatts -eq 18.5) -and ($parsedObj.AutoAdjust -eq $true)) '原子 JSON 写入内容正确'
  Assert-True ((Get-TempFileCount -Directory $tempDir -Pattern '*.tmp.*') -eq 0) '原子 JSON 写入后没有临时文件残留'

  # 2. 原子写入失败路径：目标路径为目录时必须报错、保留目录且清理临时文件
  $dirTarget = Join-Path $tempDir '目标目录'
  New-Item -ItemType Directory -Path $dirTarget -Force | Out-Null
  $dirWriteFailed = $false
  try { Write-AtomicTextFile -Path $dirTarget -Content '不应写入' }
  catch { $dirWriteFailed = $true }
  Assert-True $dirWriteFailed '目标不可替换时原子写入明确报错'
  Assert-True (Test-Path -LiteralPath $dirTarget -PathType Container) '目标不可替换时原目录保持完整'
  Assert-True ((Get-TempFileCount -Directory $tempDir -Pattern '目标目录.tmp.*') -eq 0) '原子写入失败后没有遗留临时文件'

  # 3. Windows 文件占用：替换失败时明确报错且旧文件保持完整
  if ($isWindowsHost) {
    $lockPath = Join-Path $tempDir '被占用.txt'
    Write-AtomicTextFile -Path $lockPath -Content '旧内容完整'
    $writeFailed = $false
    $lockStream = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    try {
      try { Write-AtomicTextFile -Path $lockPath -Content '不应写入' }
      catch { $writeFailed = $true }
    }
    finally {
      $lockStream.Dispose()
    }
    Assert-True $writeFailed '目标文件被占用时原子写入明确报错'
    Assert-True ((Get-Content -LiteralPath $lockPath -Raw -Encoding UTF8).Trim() -eq '旧内容完整') '原子写入失败后旧文件内容保持完整'
    Assert-True ((Get-TempFileCount -Directory $tempDir -Pattern '被占用.txt.tmp.*') -eq 0) '文件占用失败后没有遗留临时文件'
  }
  else {
    Write-Output '跳过（非 Windows）：Windows 文件独占占用下的原子替换测试'
  }

  # 4. 日志目录不可创建（被同名文件占用）时，日志与状态写入不抛异常
  $blockedLogDir = Join-Path $tempDir '日志不可用'
  Set-Content -LiteralPath $blockedLogDir -Value 'blocked' -Encoding UTF8
  $LogDir = $blockedLogDir
  $LogPath = Join-Path $LogDir 'power-saving.log'
  $OldLogPath = Join-Path $LogDir 'power-saving.old.log'
  $StatusPath = Join-Path $LogDir 'current-status.txt'
  $logThrew = $false
  try {
    Write-Log '日志目录不可用测试'
    Write-IdleStatus -Reason '日志目录不可用测试'
    $reading = [pscustomobject]@{ DischargeWatts = 12.3; RemainingWh = 40.0; ChargePercent = 66; CpuLoad = 35 }
    Write-RunningStatus -Reading $reading -AverageWatts 12.3 -TargetWatts 15.5 -Cap 18 -AutoAdjust $true -CurrentMax 45
  }
  catch { $logThrew = $true }
  Assert-True (-not $logThrew) '日志目录不可用时日志和状态写入不抛异常'
  Assert-True (-not (Test-Path -LiteralPath $LogPath)) '日志目录不可用时不会创建日志文件'

  # 5. 日志文件被独占占用时写入不抛异常，释放后能恢复写入
  $goodLogDir = Join-Path $tempDir '日志正常'
  New-Item -ItemType Directory -Path $goodLogDir -Force | Out-Null
  $LogDir = $goodLogDir
  $LogPath = Join-Path $goodLogDir 'power-saving.log'
  $OldLogPath = Join-Path $goodLogDir 'power-saving.old.log'
  $StatusPath = Join-Path $goodLogDir 'current-status.txt'
  Write-Log '初始日志'
  $lockedLogStream = [System.IO.File]::Open($LogPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
  $lockedWriteThrew = $false
  try {
    try { Write-Log '锁定期间日志' }
    catch { $lockedWriteThrew = $true }
  }
  finally {
    $lockedLogStream.Dispose()
  }
  Assert-True (-not $lockedWriteThrew) '日志文件被占用时 Write-Log 不抛异常'
  Write-Log '释放后日志'
  $logText = Get-Content -LiteralPath $LogPath -Raw -Encoding UTF8
  Assert-True ($logText -match '初始日志') '日志文件原有内容保持完整'
  Assert-True ($logText -match '释放后日志') '日志文件释放后恢复写入'

  # 6. Windows 下轮转目标被占用时跳过轮转并继续写当前日志
  if ($isWindowsHost) {
    [System.IO.File]::WriteAllBytes($LogPath, (New-Object byte[] (2MB + 16)))
    $blockedOldLog = [System.IO.File]::Open($OldLogPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    $beforeLength = (Get-Item -LiteralPath $LogPath).Length
    $rotationThrew = $false
    try {
      try { Write-Log '轮转失败后继续写入' }
      catch { $rotationThrew = $true }
    }
    finally {
      $blockedOldLog.Dispose()
    }
    Assert-True (-not $rotationThrew) '日志轮转目标被占用时 Write-Log 不抛异常'
    Assert-True ((Get-Item -LiteralPath $LogPath).Length -gt $beforeLength) '日志轮转失败后继续写入当前日志'
  }
  else {
    Write-Output '跳过（非 Windows）：日志轮转目标被占用测试'
  }

  # 7. 状态文本原子写入可用
  Write-IdleStatus -Reason '正常状态写入'
  Assert-True ((Get-Content -LiteralPath $StatusPath -Raw -Encoding UTF8) -match '状态：未运行') '状态文本通过原子写入更新'
  Assert-True ((Get-TempFileCount -Directory $goodLogDir -Pattern 'current-status.txt.tmp.*') -eq 0) '状态文本写入后没有临时文件残留'

  # 8. 日志完全不可用时，恢复流程仍能恢复原方案并清理事务
  $restoreStatePath = Join-Path $tempDir 'state.json'
  $restoreTransactionPath = Join-Path $tempDir 'power-plan-transaction.json'
  $restoreStopPath = Join-Path $tempDir 'stop-power-saving.request'
  $StatePath = $restoreStatePath
  $TransactionPath = $restoreTransactionPath
  $StopPath = $restoreStopPath
  $LogDir = $blockedLogDir
  $LogPath = Join-Path $LogDir 'power-saving.log'
  $OldLogPath = Join-Path $LogDir 'power-saving.old.log'
  $StatusPath = Join-Path $LogDir 'current-status.txt'

  $script:mockOriginal = '11111111-1111-4111-8111-111111111111'
  $script:mockSaver = '22222222-2222-4222-8222-222222222222'
  $script:mockActive = $script:mockSaver
  $script:mockSchemes = @{ $script:mockOriginal = $true; $script:mockSaver = $true }
  function Get-ActiveSchemeGuid { return [string]$script:mockActive }
  function Test-SchemeExists { param([string]$Guid) return $script:mockSchemes.ContainsKey(([string]$Guid).ToLowerInvariant()) }
  function Set-ActiveScheme { param([string]$Guid) $script:mockActive = ([string]$Guid).ToLowerInvariant() }
  function Set-BalancedScheme { $script:mockActive = $script:mockOriginal }
  function Remove-PowerScheme {
    param([string]$Guid)
    $normalized = ([string]$Guid).ToLowerInvariant()
    if ($script:mockSchemes.ContainsKey($normalized)) { $script:mockSchemes.Remove($normalized) }
  }

  $transaction = New-PowerTransaction -OriginalGuid $script:mockOriginal -SaverGuid $script:mockSaver -Stage 'Active'
  Save-Transaction -Transaction $transaction
  Set-Content -LiteralPath $restoreStopPath -Value 'stop' -Encoding ASCII
  Write-AtomicTextFile -Path $restoreStatePath -Content '{"OriginalSchemeGuid":"11111111-1111-4111-8111-111111111111","SaverSchemeGuid":"22222222-2222-4222-8222-222222222222"}'
  $restoreThrew = $false
  try { Restore-PowerSaving -Reason '日志不可用恢复测试' }
  catch { $restoreThrew = $true; Write-Output ('恢复异常：' + $_.Exception.Message) }
  Assert-True (-not $restoreThrew) '日志不可用时恢复流程不抛异常'
  Assert-True ($script:mockActive -eq $script:mockOriginal) '日志不可用时恢复原电源方案'
  Assert-True (-not $script:mockSchemes.ContainsKey($script:mockSaver)) '日志不可用时删除省电方案'
  Assert-True (-not (Test-Path -LiteralPath $restoreTransactionPath)) '日志不可用时清理事务文件'
  Assert-True (-not (Test-Path -LiteralPath $restoreStatePath)) '日志不可用时清理运行状态文件'
  Assert-True (-not (Test-Path -LiteralPath $restoreStopPath)) '日志不可用时清理停止请求文件'
}
finally {
  if (Test-Path -LiteralPath $tempDir) {
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
  }
}

if ($script:testFailures.Count -gt 0) {
  throw ("文件写入与日志容错测试失败：" + ($script:testFailures -join '；'))
}
Write-Output '文件写入与日志容错测试全部通过：原子写入、失败保留旧文件、日志降级、轮转失败续写、状态容错及日志不可用时恢复成功。'