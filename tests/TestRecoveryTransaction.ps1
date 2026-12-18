$ErrorActionPreference = 'Stop'
$projectDir = Split-Path -Parent $PSScriptRoot
$tempDir = Join-Path $env:TEMP ('BatterySaverTransactionTest_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
$env:POWER_SAVING_PLAN_DATA_ROOT = $tempDir
$null = . (Join-Path $projectDir 'PowerSavingWorker.ps1')

$StatePath = Join-Path $tempDir 'state.json'
$TransactionPath = Join-Path $tempDir 'power-plan-transaction.json'
$StopPath = Join-Path $tempDir 'stop-power-saving.request'
$LogDir = Join-Path $tempDir 'logs'
$LogPath = Join-Path $LogDir 'power-saving.log'
$StatusPath = Join-Path $LogDir 'current-status.txt'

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

$script:originalGuid = '11111111-1111-1111-1111-111111111111'
$script:balancedGuid = '22222222-2222-2222-2222-222222222222'
$script:saverGuid = '33333333-3333-3333-3333-333333333333'
$script:thirdGuid = '44444444-4444-4444-4444-444444444444'

$script:mockSchemes = @{}
$script:mockActive = ''
$script:mockNextSaverGuid = ''
$script:mockFailSwitch = $false
$script:mockFailBalanced = $false
$script:mockFailRemove = $false
$script:mockFailRename = $false
$script:mockFailConfigure = $false
$script:mockFailDuplicate = $false
$script:mockConfiguredMaxCpu = 0
$script:mockRenamedGuid = ''

function Reset-MockEnvironment {
  $script:mockSchemes = @{
    $script:originalGuid = '原方案'
    $script:balancedGuid = '平衡'
  }
  $script:mockActive = $script:originalGuid
  $script:mockNextSaverGuid = $script:saverGuid
  $script:mockFailSwitch = $false
  $script:mockFailBalanced = $false
  $script:mockFailRemove = $false
  $script:mockFailRename = $false
  $script:mockFailConfigure = $false
  $script:mockFailDuplicate = $false
  $script:mockConfiguredMaxCpu = 0
  $script:mockRenamedGuid = ''
  foreach ($path in @($StatePath, $TransactionPath, $StopPath)) {
    Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
  }
}

function Clear-RuntimeFiles {
  foreach ($path in @($StatePath, $TransactionPath, $StopPath)) {
    Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
  }
}

# 以下函数模拟 powercfg 行为，测试期间不会触碰真实电源方案。
function Get-ActiveSchemeGuid {
  return [string]$script:mockActive
}

function Test-SchemeExists {
  param([string]$Guid)
  if ([string]::IsNullOrWhiteSpace($Guid)) { return $false }
  return $script:mockSchemes.ContainsKey(([string]$Guid).ToLowerInvariant())
}

function Set-ActiveScheme {
  param([string]$Guid)
  if ($script:mockFailSwitch) { throw '模拟切换电源方案失败' }
  $normalized = ([string]$Guid).ToLowerInvariant()
  if (-not $script:mockSchemes.ContainsKey($normalized)) { throw "模拟切换失败：方案不存在 $normalized" }
  $script:mockActive = $normalized
}

function Set-BalancedScheme {
  if ($script:mockFailBalanced) { throw '模拟切换平衡方案失败' }
  $script:mockActive = $script:balancedGuid
}

function Remove-PowerScheme {
  param([string]$Guid)
  if ($script:mockFailRemove) { throw '模拟删除电源方案失败' }
  $normalized = ([string]$Guid).ToLowerInvariant()
  if ($script:mockActive -eq $normalized) { throw "模拟删除失败：不能删除活动方案 $normalized" }
  if ($script:mockSchemes.ContainsKey($normalized)) { $script:mockSchemes.Remove($normalized) }
}

function Get-SchemeGuidsByName {
  param([string]$Name)
  $result = @()
  foreach ($key in @($script:mockSchemes.Keys)) {
    if ($script:mockSchemes[$key] -eq $Name) { $result += $key }
  }
  return $result
}

function New-SaverScheme {
  param([string]$BaseGuid)
  if ($script:mockFailDuplicate) { throw '模拟创建电源方案失败' }
  $newGuid = $script:mockNextSaverGuid
  $script:mockSchemes[$newGuid] = '复制的原方案名'
  return $newGuid
}

function Rename-SaverScheme {
  param([string]$SaverGuid)
  if ($script:mockFailRename) { throw '模拟命名电源方案失败' }
  $normalized = ([string]$SaverGuid).ToLowerInvariant()
  if (-not $script:mockSchemes.ContainsKey($normalized)) { throw "模拟命名失败：方案不存在 $normalized" }
  $script:mockSchemes[$normalized] = $PlanName
  $script:mockRenamedGuid = $normalized
}

function Set-SaverSettings {
  param([string]$SaverGuid, [int]$MaxCpu)
  if ($script:mockFailConfigure) { throw '模拟配置省电方案失败' }
  $script:mockConfiguredMaxCpu = $MaxCpu
}

function New-TestState {
  param([string]$TransactionId)
  return [pscustomobject]@{
    OriginalSchemeGuid = $script:originalGuid
    SaverSchemeGuid = $script:saverGuid
    CurrentMax = 60
    TargetWatts = 16.0
    MaximumTargetWatts = 18.0
    AutoAdjust = $true
    TransactionId = $TransactionId
    WorkerPid = 999999
    StartedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
  }
}

try {
  # 1. 正常创建阶段写入事务并激活方案
  Reset-MockEnvironment
  $setup = New-PowerSavingSetup -WorkerInstanceId 'worker-setup-1'
  Assert-True ($setup.OriginalSchemeGuid -eq $script:originalGuid -and $setup.SaverSchemeGuid -eq $script:saverGuid) '创建事务返回正确的原方案和省电方案GUID'
  Assert-True ($script:mockActive -eq $script:saverGuid) '创建流程最后激活省电方案'
  Assert-True ($script:mockConfiguredMaxCpu -eq 60) '创建流程先配置CPU上限60%再激活'
  Assert-True ($script:mockRenamedGuid -eq $script:saverGuid) '创建流程在写入GUID后重命名省电方案'
  $journal = Read-Transaction
  Assert-True ($null -ne $journal -and $journal.Stage -eq 'Activating' -and $journal.SaverSchemeGuid -eq $script:saverGuid) '创建完成后事务记录保留Activating阶段及省电方案GUID'
  Assert-True ($journal.TransactionId -eq $setup.Transaction.TransactionId -and -not [string]::IsNullOrWhiteSpace($journal.TransactionId)) '事务记录包含持久化的事务ID'

  # 2. 正常恢复：Active 状态 + 运行状态 -> 切回原方案、删除省电方案、清理事务和状态
  $journal.Stage = 'Active'
  Save-Transaction -Transaction $journal
  $state = New-TestState -TransactionId $journal.TransactionId
  Save-State -State $state
  Set-Content -LiteralPath $StopPath -Value 'stop' -Encoding ASCII
  Restore-PowerSaving -Reason '测试正常恢复'
  Assert-True ($script:mockActive -eq $script:originalGuid) '正常恢复切回原电源方案'
  Assert-True (-not $script:mockSchemes.ContainsKey($script:saverGuid)) '正常恢复删除省电方案'
  Assert-True (-not (Test-Path -LiteralPath $TransactionPath)) '正常恢复后删除事务文件'
  Assert-True (-not (Test-Path -LiteralPath $StatePath)) '正常恢复后删除运行状态文件'
  Assert-True (-not (Test-Path -LiteralPath $StopPath)) '正常恢复后清理停止请求文件'
  Assert-True ((Test-Path -LiteralPath $StatusPath) -and ((Get-Content -LiteralPath $StatusPath -Raw) -match '未运行')) '正常恢复写入未运行状态'

  # 3. 重复恢复保持幂等
  Restore-PowerSaving -Reason '重复恢复'
  Assert-True (-not (Test-Path -LiteralPath $TransactionPath) -and -not (Test-Path -LiteralPath $StatePath)) '无事务无状态时重复恢复保持幂等'

  # 4. Preparing 无孤立方案
  Reset-MockEnvironment
  $tx = New-PowerTransaction -OriginalGuid $script:originalGuid -Stage 'Preparing'
  Save-Transaction -Transaction $tx
  Restore-PowerSaving -Reason 'Preparing空事务恢复'
  Assert-True ($script:mockActive -eq $script:originalGuid -and -not (Test-Path -LiteralPath $TransactionPath)) 'Preparing无孤立方案时仅清理事务且不改变活动方案'

  # 5. Preparing 按固定名称清理孤立方案（原方案存在）
  Reset-MockEnvironment
  $orphanGuid = '55555555-5555-5555-5555-555555555555'
  $script:mockSchemes[$orphanGuid] = $PlanName
  $script:mockActive = $orphanGuid
  $tx = New-PowerTransaction -OriginalGuid $script:originalGuid -Stage 'Preparing'
  Save-Transaction -Transaction $tx
  Restore-PowerSaving -Reason '清理孤立方案'
  Assert-True ($script:mockActive -eq $script:originalGuid) 'Preparing孤立方案正在使用时切回原方案'
  Assert-True (-not $script:mockSchemes.ContainsKey($orphanGuid) -and -not (Test-Path -LiteralPath $TransactionPath)) 'Preparing按固定名称清理孤立省电方案并删除事务'

  # 6. Preparing 孤立方案 + 原方案丢失 -> 回退平衡方案
  Reset-MockEnvironment
  $orphanGuid2 = '66666666-6666-6666-6666-666666666666'
  $script:mockSchemes.Remove($script:originalGuid)
  $script:mockSchemes[$orphanGuid2] = $PlanName
  $script:mockActive = $orphanGuid2
  $tx = New-PowerTransaction -OriginalGuid $script:originalGuid -Stage 'Preparing'
  Save-Transaction -Transaction $tx
  Restore-PowerSaving -Reason '孤立方案回退平衡'
  Assert-True ($script:mockActive -eq $script:balancedGuid) 'Preparing原方案不存在且孤立方案活动时回退平衡方案'
  Assert-True (-not $script:mockSchemes.ContainsKey($orphanGuid2) -and -not (Test-Path -LiteralPath $TransactionPath)) 'Preparing回退平衡后清理孤立方案'

  # 7. Created 阶段崩溃：省电方案未激活，直接删除
  Reset-MockEnvironment
  $script:mockSchemes[$script:saverGuid] = $PlanName
  $script:mockActive = $script:originalGuid
  $tx = New-PowerTransaction -OriginalGuid $script:originalGuid -SaverGuid $script:saverGuid -Stage 'Created'
  Save-Transaction -Transaction $tx
  Restore-PowerSaving -Reason 'Created阶段恢复'
  Assert-True ($script:mockActive -eq $script:originalGuid -and -not $script:mockSchemes.ContainsKey($script:saverGuid) -and -not (Test-Path -LiteralPath $TransactionPath)) 'Created阶段崩溃后可保留原方案、删除省电方案并清理事务'

  # 8. Activating/Active 阶段崩溃：省电方案正在使用且尚未保存运行状态
  Reset-MockEnvironment
  $script:mockSchemes[$script:saverGuid] = $PlanName
  $script:mockActive = $script:saverGuid
  $tx = New-PowerTransaction -OriginalGuid $script:originalGuid -SaverGuid $script:saverGuid -Stage 'Activating'
  Save-Transaction -Transaction $tx
  Restore-PowerSaving -Reason 'Activating阶段恢复'
  Assert-True ($script:mockActive -eq $script:originalGuid -and -not $script:mockSchemes.ContainsKey($script:saverGuid) -and -not (Test-Path -LiteralPath $TransactionPath)) '激活后写状态前崩溃仍可恢复原方案并删除省电方案'

  # 9. Restoring 阶段再次崩溃：当前已切回原方案，只需完成删除
  Reset-MockEnvironment
  $script:mockSchemes[$script:saverGuid] = $PlanName
  $script:mockActive = $script:originalGuid
  $tx = New-PowerTransaction -OriginalGuid $script:originalGuid -SaverGuid $script:saverGuid -Stage 'Restoring'
  Save-Transaction -Transaction $tx
  Restore-PowerSaving -Reason 'Restoring阶段重入'
  Assert-True ($script:mockActive -eq $script:originalGuid -and -not $script:mockSchemes.ContainsKey($script:saverGuid) -and -not (Test-Path -LiteralPath $TransactionPath)) '恢复中途崩溃后重入只完成剩余清理'

  # 10. 旧版运行状态无事务文件仍可恢复
  Reset-MockEnvironment
  $script:mockSchemes[$script:saverGuid] = $PlanName
  $script:mockActive = $script:saverGuid
  $legacyState = [pscustomobject]@{
    OriginalSchemeGuid = $script:originalGuid
    SaverSchemeGuid = $script:saverGuid
    CurrentMax = 60
    TargetWatts = 16.0
    MaximumTargetWatts = 18.0
    AutoAdjust = $true
    WorkerPid = 999999
    StartedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
  }
  Save-State -State $legacyState
  Restore-PowerSaving -Reason '旧状态恢复'
  Assert-True ($script:mockActive -eq $script:originalGuid -and -not $script:mockSchemes.ContainsKey($script:saverGuid)) '旧版状态无事务文件时仍能恢复原方案并删除省电方案'
  Assert-True (-not (Test-Path -LiteralPath $StatePath) -and -not (Test-Path -LiteralPath $TransactionPath)) '旧版状态恢复后清理状态及临时事务'

  # 11. 用户切换到第三方方案：保留当前方案，只删除省电方案
  Reset-MockEnvironment
  $script:mockSchemes[$script:saverGuid] = $PlanName
  $script:mockSchemes[$script:thirdGuid] = '用户自定义方案'
  $script:mockActive = $script:thirdGuid
  $tx = New-PowerTransaction -OriginalGuid $script:originalGuid -SaverGuid $script:saverGuid -Stage 'Active'
  Save-Transaction -Transaction $tx
  Restore-PowerSaving -Reason '保留第三方方案'
  Assert-True ($script:mockActive -eq $script:thirdGuid) '第三方方案已激活时保留当前活动方案'
  Assert-True (-not $script:mockSchemes.ContainsKey($script:saverGuid) -and -not (Test-Path -LiteralPath $TransactionPath)) '保留第三方方案时仍删除省电方案并清理事务'

  # 12. 原方案被删除：回退平衡方案
  Reset-MockEnvironment
  $script:mockSchemes.Remove($script:originalGuid)
  $script:mockSchemes[$script:saverGuid] = $PlanName
  $script:mockActive = $script:saverGuid
  $tx = New-PowerTransaction -OriginalGuid $script:originalGuid -SaverGuid $script:saverGuid -Stage 'Active'
  Save-Transaction -Transaction $tx
  Restore-PowerSaving -Reason '原方案已删除'
  Assert-True ($script:mockActive -eq $script:balancedGuid) '原方案不存在时回退系统平衡方案'
  Assert-True (-not $script:mockSchemes.ContainsKey($script:saverGuid) -and -not (Test-Path -LiteralPath $TransactionPath)) '回退平衡后仍删除省电方案并清理事务'

  # 13. 切换失败：保留 RestorePending 并重试成功
  Reset-MockEnvironment
  $script:mockSchemes[$script:saverGuid] = $PlanName
  $script:mockActive = $script:saverGuid
  $tx = New-PowerTransaction -OriginalGuid $script:originalGuid -SaverGuid $script:saverGuid -Stage 'Active'
  Save-Transaction -Transaction $tx
  Save-State -State (New-TestState -TransactionId $tx.TransactionId)
  $script:mockFailSwitch = $true
  $firstError = ''
  try { Restore-PowerSaving -Reason '切换失败测试' } catch { $firstError = $_.Exception.Message }
  Assert-True ($firstError -match '恢复电源方案失败' -and $firstError -match '待恢复记录') '切换失败时返回明确恢复错误'
  $pending = Read-Transaction
  Assert-True ($null -ne $pending -and $pending.Stage -eq 'RestorePending' -and $pending.Attempts -eq 1 -and -not [string]::IsNullOrWhiteSpace($pending.LastError)) '切换失败后保留RestorePending事务和错误信息'
  Assert-True (-not (Test-Path -LiteralPath $StatePath)) '恢复失败时已移除运行状态避免托盘显示陈旧信息'
  Assert-True ($script:mockSchemes.ContainsKey($script:saverGuid) -and $script:mockActive -eq $script:saverGuid) '切换失败时省电方案尚未删除'
  try { Restore-PowerSaving -Reason '切换失败重试' } catch { }
  $pendingAgain = Read-Transaction
  Assert-True ($null -ne $pendingAgain -and $pendingAgain.Attempts -eq 2) '再次失败时事务重试次数递增'
  $script:mockFailSwitch = $false
  Restore-PowerSaving -Reason '重试成功'
  Assert-True ($script:mockActive -eq $script:originalGuid -and -not $script:mockSchemes.ContainsKey($script:saverGuid) -and -not (Test-Path -LiteralPath $TransactionPath)) '恢复重试成功后切回原方案并清理事务'

  # 14. 删除失败：保留事务，重试成功
  Reset-MockEnvironment
  $script:mockSchemes[$script:saverGuid] = $PlanName
  $script:mockActive = $script:originalGuid
  $tx = New-PowerTransaction -OriginalGuid $script:originalGuid -SaverGuid $script:saverGuid -Stage 'Active'
  Save-Transaction -Transaction $tx
  $script:mockFailRemove = $true
  $removeError = ''
  try { Restore-PowerSaving -Reason '删除失败测试' } catch { $removeError = $_.Exception.Message }
  Assert-True ($removeError -match '删除') '删除省电方案失败时返回明确错误'
  $pendingRemove = Read-Transaction
  Assert-True ($null -ne $pendingRemove -and $pendingRemove.Stage -eq 'RestorePending') '删除失败后保留RestorePending事务'
  $script:mockFailRemove = $false
  Restore-PowerSaving -Reason '删除失败重试'
  Assert-True (-not $script:mockSchemes.ContainsKey($script:saverGuid) -and -not (Test-Path -LiteralPath $TransactionPath)) '删除重试成功后清理省电方案和事务'

  # 15. 创建阶段失败后的回滚
  Reset-MockEnvironment
  $script:mockFailSwitch = $true
  $setupError = ''
  try { New-PowerSavingSetup -WorkerInstanceId 'worker-fail-1' } catch { $setupError = $_.Exception.Message }
  Assert-True ($setupError -match '模拟切换电源方案失败') '创建阶段激活失败时抛出错误'
  $failedJournal = Read-Transaction
  Assert-True ($null -ne $failedJournal -and $failedJournal.SaverSchemeGuid -eq $script:saverGuid -and $failedJournal.Stage -eq 'Activating') '激活失败时事务已持有省电方案GUID'
  $script:mockFailSwitch = $false
  Restore-PowerSaving -Reason '创建失败回滚'
  Assert-True ($script:mockActive -eq $script:originalGuid -and -not $script:mockSchemes.ContainsKey($script:saverGuid) -and -not (Test-Path -LiteralPath $TransactionPath)) '创建失败后的恢复可切回原方案并删除省电方案'

  # 16. 配置失败后回滚
  Reset-MockEnvironment
  $script:mockFailConfigure = $true
  try { New-PowerSavingSetup -WorkerInstanceId 'worker-fail-2' } catch { }
  $script:mockFailConfigure = $false
  $failedJournal2 = Read-Transaction
  Assert-True ($null -ne $failedJournal2 -and $failedJournal2.SaverSchemeGuid -eq $script:saverGuid -and $failedJournal2.Stage -eq 'Created') '配置失败时事务记录Created阶段和省电方案GUID'
  Restore-PowerSaving -Reason '配置失败回滚'
  Assert-True ($script:mockActive -eq $script:originalGuid -and -not $script:mockSchemes.ContainsKey($script:saverGuid) -and -not (Test-Path -LiteralPath $TransactionPath)) '配置失败后能删除省电方案并恢复原方案'

  # 17. 事务文件损坏时明确报错且不误删运行状态
  Reset-MockEnvironment
  Set-Content -LiteralPath $TransactionPath -Value '{invalid json' -Encoding UTF8
  Set-Content -LiteralPath $StatePath -Value '{"OriginalSchemeGuid":"x"}' -Encoding UTF8
  $corruptError = ''
  try { Restore-PowerSaving -Reason '事务损坏测试' } catch { $corruptError = $_.Exception.Message }
  Assert-True ($corruptError -match '事务文件损坏') '事务文件损坏时明确报错'
  Assert-True ((Test-Path -LiteralPath $StatePath) -and (Test-Path -LiteralPath $TransactionPath)) '事务损坏时不删除原文件和运行状态'

  # 18. 状态文件损坏且无事务记录时明确报错
  Clear-RuntimeFiles
  Set-Content -LiteralPath $StatePath -Value '{invalid json' -Encoding UTF8
  $corruptStateError = ''
  try { Restore-PowerSaving -Reason '状态损坏测试' } catch { $corruptStateError = $_.Exception.Message }
  Assert-True ($corruptStateError -match '运行状态文件损坏') '状态文件损坏且无事务记录时明确报错'
}
finally {
  Clear-RuntimeFiles
  Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:testFailures.Count -gt 0) {
  throw "恢复事务测试失败 $($script:testFailures.Count) 项。"
}
Write-Output '恢复事务测试全部通过：创建阶段写前记录、各阶段崩溃恢复、旧状态兼容、第三方方案保留、原方案缺失回退、失败待恢复重试与损坏保护。'