# 测试配置修订与回执.ps1
# 只读测试：覆盖配置架构版本/修订号、保存递增、worker 回执和界面状态判断。
# 使用临时目录和临时配置，不修改正式配置、日志或电源状态。

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $projectRoot 'SettingsValidation.ps1')
. (Join-Path $projectRoot 'AtomicFileWrite.ps1')

function Assert-True {
  param([bool]$Condition, [string]$Message)
  if (-not $Condition) { throw $Message }
}

function Assert-Equal {
  param([object]$Actual, [object]$Expected, [string]$Message)
  if ([string]$Actual -ne [string]$Expected) {
    throw ("{0} 实际=[{1}] 期望=[{2}]" -f $Message, $Actual, $Expected)
  }
}

function Assert-Contains {
  param([string]$Text, [string]$Substring, [string]$Message)
  if ($null -eq $Text -or $Text.IndexOf($Substring) -lt 0) {
    throw ("{0} 文本=[{1}] 应包含=[{2}]" -f $Message, $Text, $Substring)
  }
}

function Write-TestText {
  param([string]$Path, [string]$Content)
  Set-Content -LiteralPath $Path -Value $Content -Encoding UTF8
}

function New-ControlResult {
  param(
    [bool]$ReadSucceeded,
    [double]$MaximumTargetWatts = 18.0,
    [bool]$AutoAdjust = $true,
    [int]$SchemaVersion = 2,
    [int]$Revision = 1,
    [string]$ErrorMessage = '',
    [int]$ErrorRevision = 0
  )
  return [pscustomobject]@{
    MaximumTargetWatts = $MaximumTargetWatts
    AutoAdjust = $AutoAdjust
    SchemaVersion = $SchemaVersion
    Revision = $Revision
    ReadSucceeded = $ReadSucceeded
    ErrorMessage = $ErrorMessage
    ErrorRevision = $ErrorRevision
  }
}

$tempDir = Join-Path $env:TEMP ('省电配置回执测试_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
$originalLocation = Get-Location
try {
  Set-Location -LiteralPath $projectRoot

  # 1. 共享配置读取、兼容旧配置与修订号保存
  $settingsPath = Join-Path $tempDir 'settings.json'
  Write-TestText $settingsPath '{"MaximumTargetWatts":19.5,"AutoAdjust":false,"IsCustom":true,"UpdatedAt":"2026-12-17T00:00:00+08:00"}'
  $parsed = Read-PowerSettingsFile -Path $settingsPath
  Assert-True $parsed.Success '旧配置应读取成功'
  Assert-Equal $parsed.SchemaVersion 1 '旧配置架构版本应为 1'
  Assert-Equal $parsed.Revision 0 '旧配置修订号应为 0'
  Assert-Equal $parsed.MaximumTargetWatts 19.5 '旧配置瓦数读取错误'
  Assert-Equal $parsed.AutoAdjust 'False' '旧配置自动调节读取错误'
  Assert-Equal $parsed.IsCustom 'True' '旧配置自定义标记读取错误'

  Write-TestText $settingsPath '{"SchemaVersion":2,"Revision":7,"MaximumTargetWatts":16.5,"AutoAdjust":true,"IsCustom":false}'
  $parsed = Read-PowerSettingsFile -Path $settingsPath
  Assert-True $parsed.Success '新架构配置应读取成功'
  Assert-Equal $parsed.SchemaVersion 2 '新架构版本读取错误'
  Assert-Equal $parsed.Revision 7 '新架构修订号读取错误'
  Assert-Equal $parsed.MaximumTargetWatts 16.5 '新架构瓦数读取错误'

  Write-TestText $settingsPath '{"SchemaVersion":2,"Revision":9,"MaximumTargetWatts":0.001,"AutoAdjust":true}'
  $parsed = Read-PowerSettingsFile -Path $settingsPath
  Assert-True (-not $parsed.Success) '非法瓦数配置应读取失败'
  Assert-Equal $parsed.Revision 9 '非法配置应保留可解析的修订号作为错误回执'
  Assert-Contains $parsed.ErrorMessage '瓦数无效' '非法瓦数配置错误原因不正确'

  Write-TestText $settingsPath '{"SchemaVersion":2,"MaximumTargetWatts":18,"AutoAdjust":true}'
  $parsed = Read-PowerSettingsFile -Path $settingsPath
  Assert-True (-not $parsed.Success) '新架构缺少修订号应失败'
  Assert-Contains $parsed.ErrorMessage '缺少修订号' '缺少修订号提示不正确'

  Write-TestText $settingsPath '{"SchemaVersion":2,"Revision":0,"MaximumTargetWatts":18,"AutoAdjust":true}'
  $parsed = Read-PowerSettingsFile -Path $settingsPath
  Assert-True (-not $parsed.Success) '新架构修订号 0 应失败'
  Assert-Contains $parsed.ErrorMessage '正整数' '修订号 0 提示不正确'

  Write-TestText $settingsPath '{"SchemaVersion":2,"Revision":1.5,"MaximumTargetWatts":18,"AutoAdjust":true}'
  $parsed = Read-PowerSettingsFile -Path $settingsPath
  Assert-True (-not $parsed.Success) '非整数修订号应失败'
  Assert-Contains $parsed.ErrorMessage '修订号字段无效' '非整数修订号提示不正确'

  Write-TestText $settingsPath '{"SchemaVersion":3,"Revision":12,"MaximumTargetWatts":18,"AutoAdjust":true}'
  $parsed = Read-PowerSettingsFile -Path $settingsPath
  Assert-True (-not $parsed.Success) '过新架构版本应失败'
  Assert-Equal $parsed.Revision 12 '过新架构配置应保留修订号'
  Assert-Contains $parsed.ErrorMessage '过新' '过新架构版本提示不正确'

  Write-TestText $settingsPath '{bad json'
  $parsed = Read-PowerSettingsFile -Path $settingsPath
  Assert-True (-not $parsed.Success) '损坏 JSON 应失败'
  Assert-True (-not [string]::IsNullOrWhiteSpace($parsed.ErrorMessage)) '损坏 JSON 应返回错误原因'

  $missingPath = Join-Path $tempDir '不存在.json'
  $parsed = Read-PowerSettingsFile -Path $missingPath
  Assert-True (-not $parsed.Success -and -not $parsed.FileExists) '缺失配置应返回失败且标记文件不存在'

  $savePath = Join-Path $tempDir '保存测试.json'
  $saved = Save-PowerSettingsFile -Path $savePath -MaximumTargetWatts 18 -AutoAdjust $true -IsCustom $false
  Assert-Equal $saved.SchemaVersion 2 '首次保存架构版本应为 2'
  Assert-Equal $saved.Revision 1 '首次保存修订号应为 1'
  $saved = Save-PowerSettingsFile -Path $savePath -MaximumTargetWatts 17.5 -AutoAdjust $false -IsCustom $true
  Assert-Equal $saved.Revision 2 '第二次保存修订号应为 2'
  $saved = Save-PowerSettingsFile -Path $savePath -MaximumTargetWatts 17.5 -AutoAdjust $false -IsCustom $true
  Assert-Equal $saved.Revision 3 '相同内容再次保存修订号应递增到 3'
  $persisted = Read-PowerSettingsFile -Path $savePath
  Assert-True $persisted.Success '保存后的配置应可读取'
  Assert-Equal $persisted.Revision 3 '保存后的文件修订号错误'
  Assert-Equal $persisted.MaximumTargetWatts 17.5 '保存后的文件瓦数错误'
  Assert-Equal $persisted.AutoAdjust 'False' '保存后的文件自动调节错误'
  Assert-Equal $persisted.IsCustom 'True' '保存后的文件自定义标记错误'
  $saveFailed = $false
  try { $null = Save-PowerSettingsFile -Path $savePath -MaximumTargetWatts 4.9 -AutoAdjust $true -IsCustom $false }
  catch { $saveFailed = $true }
  Assert-True $saveFailed '非法瓦数保存应被拒绝'
  $persisted = Read-PowerSettingsFile -Path $savePath
  Assert-Equal $persisted.Revision 3 '保存失败不应改变修订号'
  $tempFiles = @(Get-ChildItem -LiteralPath $tempDir -Filter '*.tmp.*' -Force -ErrorAction SilentlyContinue)
  Assert-Equal $tempFiles.Count 0 '保存后不应遗留临时文件'

  Write-TestText $settingsPath '{"MaximumTargetWatts":20,"AutoAdjust":true,"IsCustom":false}'
  Assert-Equal (Get-NextPowerSettingsRevision -Path $settingsPath) 1 '旧配置下一次修订号应为 1'
  $saved = Save-PowerSettingsFile -Path $settingsPath -MaximumTargetWatts 20 -AutoAdjust $true -IsCustom $false
  Assert-Equal $saved.Revision 1 '旧配置首次保存修订号应为 1'
  Assert-Equal $saved.SchemaVersion 2 '旧配置保存后应升级为架构版本 2'
  Assert-Equal (Get-NextPowerSettingsRevision -Path $missingPath) 1 '缺失配置下一次修订号应为 1'

  # 2. worker 配置读取与回退
  $env:POWER_SAVING_PLAN_DATA_ROOT = $tempDir
  $null = . (Join-Path $projectRoot 'PowerSavingWorker.ps1')
  $workerSettingsPath = Join-Path $tempDir 'worker设置.json'
  $workerLogDir = Join-Path $tempDir 'logs'
  New-Item -ItemType Directory -Path $workerLogDir -Force | Out-Null
  $SettingsPath = $workerSettingsPath
  $LogDir = $workerLogDir
  $LogPath = Join-Path $workerLogDir 'power-saving.log'
  $OldLogPath = Join-Path $workerLogDir 'power-saving.old.log'
  $script:LastValidControlSettings = $null
  $script:LastSettingsError = ''

  function Get-WorkerLogCount {
    if (-not (Test-Path -LiteralPath $LogPath)) { return 0 }
    return @(Get-Content -LiteralPath $LogPath -ErrorAction SilentlyContinue).Count
  }

  $control = Read-ControlSettings
  Assert-True (-not $control.ReadSucceeded) '缺失配置时 worker 应标记读取失败'
  Assert-Equal $control.MaximumTargetWatts 18 '缺失配置时默认瓦数应回退到 18'
  Assert-Equal $control.AutoAdjust 'True' '缺失配置时自动调节应默认开启'
  Assert-Equal $control.ErrorRevision 0 '缺失配置错误修订号应为 0'
  $logCount = Get-WorkerLogCount
  $null = Read-ControlSettings
  Assert-Equal (Get-WorkerLogCount) $logCount '缺失配置日志不应重复写入'

  Write-TestText $workerSettingsPath '{"MaximumTargetWatts":19.5,"AutoAdjust":false,"IsCustom":true}'
  $control = Read-ControlSettings
  Assert-True $control.ReadSucceeded '旧配置 worker 应读取成功'
  Assert-Equal $control.SchemaVersion 1 '旧配置 worker 架构版本应为 1'
  Assert-Equal $control.Revision 0 '旧配置 worker 修订号应为 0'
  Assert-Equal $control.MaximumTargetWatts 19.5 '旧配置 worker 瓦数错误'
  Assert-Equal $control.AutoAdjust 'False' '旧配置 worker 自动调节错误'

  Write-TestText $workerSettingsPath '{"SchemaVersion":2,"Revision":3,"MaximumTargetWatts":16.5,"AutoAdjust":true,"IsCustom":false}'
  $control = Read-ControlSettings
  Assert-True $control.ReadSucceeded '新架构配置 worker 应读取成功'
  Assert-Equal $control.SchemaVersion 2 '新架构 worker 架构版本错误'
  Assert-Equal $control.Revision 3 '新架构 worker 修订号错误'
  Assert-Equal $control.MaximumTargetWatts 16.5 '新架构 worker 瓦数错误'

  Write-TestText $workerSettingsPath '{"SchemaVersion":2,"Revision":4,"MaximumTargetWatts":0.001,"AutoAdjust":true}'
  $control = Read-ControlSettings
  Assert-True (-not $control.ReadSucceeded) '非法配置 worker 应标记读取失败'
  Assert-Equal $control.MaximumTargetWatts 16.5 '非法配置后应保留上次有效瓦数'
  Assert-Equal $control.AutoAdjust 'True' '非法配置后应保留上次有效自动调节'
  Assert-Equal $control.ErrorRevision 4 '非法配置错误修订号应为 4'
  Assert-Contains $control.ErrorMessage '瓦数无效' 'worker 非法配置错误原因不正确'
  $logCount = Get-WorkerLogCount
  $null = Read-ControlSettings
  Assert-Equal (Get-WorkerLogCount) $logCount '重复非法配置日志不应刷屏'

  Write-TestText $workerSettingsPath '{"SchemaVersion":2,"Revision":5,"MaximumTargetWatts":17,"AutoAdjust":false}'
  $control = Read-ControlSettings
  Assert-True $control.ReadSucceeded '恢复合法配置 worker 应读取成功'
  Assert-Equal $control.Revision 5 '恢复后的 worker 修订号错误'
  Assert-Equal $control.MaximumTargetWatts 17 '恢复后的 worker 瓦数错误'
  Assert-Equal $control.AutoAdjust 'False' '恢复后的 worker 自动调节错误'

  Remove-Item -LiteralPath $workerSettingsPath -Force
  $control = Read-ControlSettings
  Assert-True (-not $control.ReadSucceeded) '运行中删除配置应标记失败'
  Assert-Equal $control.MaximumTargetWatts 17 '删除配置后应保留上次有效瓦数'
  Assert-Equal $control.ErrorRevision 0 '删除配置错误修订号应为 0'

  Write-TestText $workerSettingsPath '{"MaximumTargetWatts":20,"AutoAdjust":true,"IsCustom":false}'
  $control = Read-ControlSettings
  Assert-True $control.ReadSucceeded '重新出现旧配置 worker 应读取成功'
  Assert-Equal $control.Revision 0 '重新出现旧配置修订号应为 0'
  Assert-Equal $control.MaximumTargetWatts 20 '重新出现旧配置瓦数错误'

  # 3. worker 回执更新与状态兼容
  $state = [pscustomobject]@{
    MaximumTargetWatts = 18.0
    AutoAdjust = $true
    AppliedConfigSchemaVersion = 2
    AppliedConfigRevision = 1
    ConfigAppliedAtUtc = '2020-01-01T00:00:00.0000000Z'
    ConfigApplyError = ''
    ConfigApplyErrorRevision = 0
    ConfigApplyErrorAtUtc = ''
  }
  $t1 = [DateTime]::UtcNow
  $update = Update-WorkerConfigReceipt -State $state -Control (New-ControlResult -ReadSucceeded $true -MaximumTargetWatts 16 -AutoAdjust $false -SchemaVersion 2 -Revision 2) -NowUtc $t1
  Assert-True ($update.ControlChanged -and $update.ReceiptChanged) '参数变化应同时更新控制值和回执'
  Assert-Equal $state.MaximumTargetWatts 16 '回执更新后状态瓦数错误'
  Assert-Equal $state.AutoAdjust 'False' '回执更新后状态自动调节错误'
  Assert-Equal $state.AppliedConfigRevision 2 '回执更新后应用修订号错误'
  Assert-Equal $state.AppliedConfigSchemaVersion 2 '回执更新后应用架构版本错误'
  Assert-Equal $state.ConfigAppliedAtUtc $t1.ToString('o') '回执更新时间错误'

  $t2 = $t1.AddSeconds(5)
  $update = Update-WorkerConfigReceipt -State $state -Control (New-ControlResult -ReadSucceeded $true -MaximumTargetWatts 16 -AutoAdjust $false -SchemaVersion 2 -Revision 2) -NowUtc $t2
  Assert-True (-not $update.ControlChanged -and -not $update.ReceiptChanged) '重复读取相同修订不应重复更新回执'
  Assert-Equal $state.ConfigAppliedAtUtc $t1.ToString('o') '重复读取不应改变应用时间'

  $t3 = $t1.AddSeconds(10)
  $update = Update-WorkerConfigReceipt -State $state -Control (New-ControlResult -ReadSucceeded $true -MaximumTargetWatts 16 -AutoAdjust $false -SchemaVersion 2 -Revision 3) -NowUtc $t3
  Assert-True (-not $update.ControlChanged -and $update.ReceiptChanged) '仅修订号变化应更新回执但不改变控制值'
  Assert-Equal $state.AppliedConfigRevision 3 '仅修订号变化后应用修订号错误'
  Assert-Equal $state.MaximumTargetWatts 16 '仅修订号变化不应改变状态瓦数'
  Assert-Equal $state.ConfigAppliedAtUtc $t3.ToString('o') '仅修订号变化应更新应用时间'

  $t4 = $t1.AddSeconds(15)
  $update = Update-WorkerConfigReceipt -State $state -Control (New-ControlResult -ReadSucceeded $false -ErrorMessage '功耗设置读取失败：瓦数无效' -ErrorRevision 4) -NowUtc $t4
  Assert-True (-not $update.ControlChanged -and -not $update.ReceiptChanged -and $update.ErrorChanged) '非法配置应只写入错误回执'
  Assert-Equal $state.AppliedConfigRevision 3 '非法配置不应覆盖上次已应用修订号'
  Assert-Equal $state.MaximumTargetWatts 16 '非法配置不应覆盖已应用瓦数'
  Assert-Contains $state.ConfigApplyError '瓦数无效' '状态错误原因不正确'
  Assert-Equal $state.ConfigApplyErrorRevision 4 '状态错误修订号不正确'
  Assert-Equal $state.ConfigApplyErrorAtUtc $t4.ToString('o') '状态错误时间不正确'

  $t5 = $t4.AddSeconds(5)
  $update = Update-WorkerConfigReceipt -State $state -Control (New-ControlResult -ReadSucceeded $false -ErrorMessage '功耗设置读取失败：瓦数无效' -ErrorRevision 4) -NowUtc $t5
  Assert-True (-not $update.ErrorChanged) '重复相同错误不应重复更新时间'
  Assert-Equal $state.ConfigApplyErrorAtUtc $t4.ToString('o') '重复相同错误不应改变错误时间'

  $t6 = $t4.AddSeconds(10)
  $update = Update-WorkerConfigReceipt -State $state -Control (New-ControlResult -ReadSucceeded $true -MaximumTargetWatts 16 -AutoAdjust $false -SchemaVersion 2 -Revision 5) -NowUtc $t6
  Assert-True (-not $update.ControlChanged -and $update.ReceiptChanged -and $update.ErrorCleared) '恢复合法配置应清空错误并更新回执'
  Assert-Equal $state.AppliedConfigRevision 5 '恢复后应用修订号错误'
  Assert-Equal $state.ConfigApplyError '' '恢复后状态错误未清空'
  Assert-Equal $state.ConfigApplyErrorRevision 0 '恢复后错误修订号未清零'
  Assert-Equal $state.ConfigApplyErrorAtUtc '' '恢复后错误时间未清空'

  $oldState = [pscustomobject]@{ MaximumTargetWatts = 18.0; AutoAdjust = $true }
  $update = Update-WorkerConfigReceipt -State $oldState -Control (New-ControlResult -ReadSucceeded $true -MaximumTargetWatts 18 -AutoAdjust $true -SchemaVersion 1 -Revision 0) -NowUtc $t6
  Assert-True (-not $update.ControlChanged -and $update.ReceiptChanged) '旧状态缺少回执字段时应补写回执'
  Assert-Equal $oldState.AppliedConfigRevision 0 '旧状态补写修订号错误'

  # 4. 界面回执状态判断
  $settingsResult = Read-PowerSettingsFile -Path $savePath
  $matchingState = [pscustomobject]@{
    MaximumTargetWatts = 17.5
    AutoAdjust = $false
    AppliedConfigSchemaVersion = 2
    AppliedConfigRevision = 3
    ConfigAppliedAtUtc = [DateTime]::UtcNow.ToString('o')
    ConfigApplyError = ''
    ConfigApplyErrorRevision = 0
    ConfigApplyErrorAtUtc = ''
  }

  $status = Get-PowerSettingsReceiptStatus -Settings $settingsResult -State $null -StateExists $false -WorkerAlive $false
  Assert-Equal $status.Status 'Idle' '无运行状态时状态应为 Idle'
  Assert-Contains $status.Text '省电未运行' '无运行状态提示不正确'

  $missingSettings = [pscustomobject]@{ Success = $false; FileExists = $false; ErrorMessage = '功耗设置文件不存在。' }
  $status = Get-PowerSettingsReceiptStatus -Settings $missingSettings -State $null -StateExists $false -WorkerAlive $false
  Assert-Equal $status.Status 'Default' '首次运行缺少配置文件应判定为默认值而非应用失败'
  Assert-Contains $status.Text '尚未保存自定义设置' '首次运行提示应说明使用默认值'
  Assert-True (-not $status.Text.Contains('应用失败')) '首次运行不应显示应用失败'

  $status = Get-PowerSettingsReceiptStatus -Settings $settingsResult -State $matchingState -StateExists $true -WorkerAlive $true
  Assert-Equal $status.Status 'Applied' '匹配回执应判定为 Applied'
  Assert-Contains $status.Text '已生效' '已生效提示不正确'
  Assert-Contains $status.Text '修订 3' '已生效提示应包含修订号'

  $mismatchState = [pscustomobject]@{
    MaximumTargetWatts = 17.5
    AutoAdjust = $false
    AppliedConfigSchemaVersion = 2
    AppliedConfigRevision = 2
    ConfigAppliedAtUtc = [DateTime]::UtcNow.ToString('o')
    ConfigApplyError = ''
    ConfigApplyErrorRevision = 0
    ConfigApplyErrorAtUtc = ''
  }
  $status = Get-PowerSettingsReceiptStatus -Settings $settingsResult -State $mismatchState -StateExists $true -WorkerAlive $true -WaitSeconds 4 -TimeoutSeconds 15
  Assert-Equal $status.Status 'Waiting' '修订不一致应判定为 Waiting'
  Assert-Contains $status.Text '等待后台应用' '等待后台应用提示不正确'
  Assert-Contains $status.Text '修订 3' '等待提示应包含当前修订号'

  $status = Get-PowerSettingsReceiptStatus -Settings $settingsResult -State $mismatchState -StateExists $true -WorkerAlive $true -WaitSeconds 15 -TimeoutSeconds 15
  Assert-Equal $status.Status 'Timeout' '等待超时应判定为 Timeout'
  Assert-Contains $status.Text '可稍后重新打开查看' '超时提示不正确'

  $legacyState = [pscustomobject]@{ MaximumTargetWatts = 17.5; AutoAdjust = $false }
  $status = Get-PowerSettingsReceiptStatus -Settings $settingsResult -State $legacyState -StateExists $true -WorkerAlive $true
  Assert-Equal $status.Status 'UnknownLegacy' '旧版后台状态应判定为 UnknownLegacy'
  Assert-Contains $status.Text '后台版本较旧' '旧版后台提示不正确'

  $errorState = [pscustomobject]@{
    MaximumTargetWatts = 17.5
    AutoAdjust = $false
    AppliedConfigSchemaVersion = 2
    AppliedConfigRevision = 2
    ConfigAppliedAtUtc = [DateTime]::UtcNow.ToString('o')
    ConfigApplyError = '功耗设置读取失败，继续使用上次有效设置：瓦数无效：请输入 5–100 W 的数字，最多 1 位小数。'
    ConfigApplyErrorRevision = 3
    ConfigApplyErrorAtUtc = [DateTime]::UtcNow.ToString('o')
  }
  $status = Get-PowerSettingsReceiptStatus -Settings $settingsResult -State $errorState -StateExists $true -WorkerAlive $true
  Assert-Equal $status.Status 'ApplyFailed' '对应修订错误应判定为 ApplyFailed'
  Assert-Contains $status.Text '应用失败' '应用失败提示不正确'
  Assert-Contains $status.Text '瓦数无效' '应用失败提示应包含原因'
  Assert-Equal $status.Text '应用失败：瓦数无效：请输入 5–100 W 的数字，最多 1 位小数。后台继续使用上次有效设置。' '应用失败原因不应重复回退前缀'

  $oldErrorState = [pscustomobject]@{
    MaximumTargetWatts = 17.5
    AutoAdjust = $false
    AppliedConfigSchemaVersion = 2
    AppliedConfigRevision = 2
    ConfigAppliedAtUtc = [DateTime]::UtcNow.ToString('o')
    ConfigApplyError = '功耗设置读取失败：旧修订错误'
    ConfigApplyErrorRevision = 2
    ConfigApplyErrorAtUtc = [DateTime]::UtcNow.ToString('o')
  }
  $status = Get-PowerSettingsReceiptStatus -Settings $settingsResult -State $oldErrorState -StateExists $true -WorkerAlive $true
  Assert-Equal $status.Status 'Waiting' '旧修订错误不应当阻止新修订等待应用'

  $invalidSettings = [pscustomobject]@{ Success = $false; ErrorMessage = '瓦数无效：超出范围。' }
  $status = Get-PowerSettingsReceiptStatus -Settings $invalidSettings -State $errorState -StateExists $true -WorkerAlive $true
  Assert-Equal $status.Status 'ApplyFailed' '无效配置应判定为 ApplyFailed'
  Assert-Contains $status.Text '应用失败' '无效配置提示不正确'
  Assert-Contains $status.Text '瓦数无效' '无效配置提示应包含状态错误原因'
  $status = Get-PowerSettingsReceiptStatus -Settings $invalidSettings -State $null -StateExists $false -WorkerAlive $false
  Assert-Equal $status.Text '应用失败：瓦数无效：超出范围。后台继续使用上次有效设置。' '无运行状态时无效配置提示不正确'

  # 5. worker 存活与心跳判断
  $now = [DateTime]::UtcNow
  $aliveState = [pscustomobject]@{
    WorkerPid = $PID
    WorkerInstanceId = 'config-receipt-test'
    WorkerStartTimeUtc = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
    HeartbeatUtc = $now.ToString('o')
  }
  Assert-True (Test-PowerSettingsWorkerAlive -State $aliveState -NowUtc $now) '当前进程和新鲜心跳应判定为存活'
  $staleState = [pscustomobject]@{
    WorkerPid = $PID
    WorkerInstanceId = 'config-receipt-test'
    WorkerStartTimeUtc = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
    HeartbeatUtc = $now.AddSeconds(-31).ToString('o')
  }
  Assert-True (-not (Test-PowerSettingsWorkerAlive -State $staleState -NowUtc $now)) '超过 30 秒心跳应判定为不存活'
  $badHeartbeatState = [pscustomobject]@{
    WorkerPid = $PID
    WorkerInstanceId = 'config-receipt-test'
    WorkerStartTimeUtc = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
    HeartbeatUtc = '不是时间'
  }
  Assert-True (-not (Test-PowerSettingsWorkerAlive -State $badHeartbeatState -NowUtc $now)) '无效心跳应判定为不存活'
  $missingPidState = [pscustomobject]@{ HeartbeatUtc = $now.ToString('o') }
  Assert-True (-not (Test-PowerSettingsWorkerAlive -State $missingPidState -NowUtc $now)) '缺少 PID 应判定为不存活'
  $deadPidState = [pscustomobject]@{
    WorkerPid = 2147483647
    WorkerInstanceId = 'config-receipt-test'
    WorkerStartTimeUtc = $now.ToString('o')
    HeartbeatUtc = $now.ToString('o')
  }
  Assert-True (-not (Test-PowerSettingsWorkerAlive -State $deadPidState -NowUtc $now)) '不存在的进程应判定为不存活'

  # 6. 跨权限（UAC）读取提权 worker 的 StartTime 报 Access Denied 时，凭完整身份+新鲜心跳仍判定存活
  $uacMockProc = [pscustomobject]@{ ProcessName = 'powershell' }
  $uacMockProc | Add-Member -MemberType ScriptMethod -Name get_StartTime -Value { throw (New-Object System.ComponentModel.Win32Exception(5, '拒绝访问')) }
  $hadGetProcessMock = Test-Path Function:\Get-Process
  function Get-Process {
    param([int]$Id, [string]$ErrorAction = 'Continue')
    if ($Id -eq 99991) { return $uacMockProc }
    return (Microsoft.PowerShell.Management\Get-Process -Id $Id -ErrorAction SilentlyContinue)
  }
  try {
    $uacFreshState = [pscustomobject]@{
      WorkerPid = 99991
      WorkerInstanceId = 'uac-elevated-worker'
      WorkerStartTimeUtc = $now.AddMinutes(-5).ToString('o')
      HeartbeatUtc = $now.AddSeconds(-2).ToString('o')
    }
    Assert-True (Test-PowerSettingsWorkerAlive -State $uacFreshState -NowUtc $now) '跨权限 StartTime 拒绝访问且心跳新鲜时应判定为存活'
    $uacStaleState = [pscustomobject]@{
      WorkerPid = 99991
      WorkerInstanceId = 'uac-elevated-worker'
      WorkerStartTimeUtc = $now.AddMinutes(-5).ToString('o')
      HeartbeatUtc = $now.AddSeconds(-35).ToString('o')
    }
    Assert-True (-not (Test-PowerSettingsWorkerAlive -State $uacStaleState -NowUtc $now)) '跨权限 StartTime 拒绝访问且心跳过期时应判定为不存活'
  }
  finally {
    if (-not $hadGetProcessMock) {
      Remove-Item -Path Function:\Get-Process -Force -ErrorAction SilentlyContinue
    }
  }
}
finally {
  Set-Location -LiteralPath $originalLocation
  Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output '配置修订与回执测试通过：旧配置兼容、修订号递增、非法配置回退与错误回执、仅修订变化不改变控制值、界面状态判断及心跳存活检查正常。'