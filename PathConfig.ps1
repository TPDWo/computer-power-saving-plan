# PathConfig.ps1
# 统一解析“程序目录（只读资源）”与“用户数据目录（可写配置、日志和运行状态）。
# 默认数据目录为 %LocalAppData%\PowerSavingPlan。
# 非提权进程可通过环境变量 POWER_SAVING_PLAN_DATA_ROOT 指向绝对路径，仅用于测试或开发隔离；
# 提权进程忽略该环境变量，避免被低权限进程借 UAC 重定向管理员写入位置。

$script:PowerSavingPlanDisplayName = 'PowerSavingPlan'
$script:PowerSavingPlanFolderName = 'PowerSavingPlan'
$script:PowerSavingPlanDataRootEnvVar = 'POWER_SAVING_PLAN_DATA_ROOT'

function Resolve-PowerSavingPlanPath {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [string]$Label = '路径'
  )
  if ([string]::IsNullOrWhiteSpace($Path)) { throw ($Label + '不能为空。') }
  $trimmed = $Path.Trim()
  if ($trimmed -match '^[A-Za-z]:(?![\\/])') { throw ($Label + '必须为绝对路径：' + $Path) }
  if (-not [System.IO.Path]::IsPathRooted($trimmed)) { throw ($Label + '必须为绝对路径：' + $Path) }
  try {
    $full = [System.IO.Path]::GetFullPath($trimmed)
  }
  catch {
    throw ($Label + '无效：' + $Path)
  }
  $root = [System.IO.Path]::GetPathRoot($full)
  if ($full.Length -gt $root.Length) {
    $full = $full.TrimEnd([char[]]@('\', '/'))
  }
  return $full
}

function Test-PowerSavingPlanProcessElevated {
  try {
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
    return [bool]$principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
  }
  catch {
    return $false
  }
}

function Get-PowerSavingPlanDefaultDataRoot {
  $base = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::LocalApplicationData)
  if ([string]::IsNullOrWhiteSpace($base)) { $base = $env:LOCALAPPDATA }
  if ([string]::IsNullOrWhiteSpace($base)) { throw '无法确定当前用户的本地应用数据目录。' }
  return (Join-Path $base $script:PowerSavingPlanFolderName)
}

function Get-PowerSavingPlanDataRoot {
  param(
    [string]$ExplicitDataRoot = '',
    [string]$ProgramRoot = ''
  )
  if (-not [string]::IsNullOrWhiteSpace($ExplicitDataRoot)) {
    return Resolve-PowerSavingPlanPath -Path $ExplicitDataRoot -Label '数据目录'
  }
  $envValue = [System.Environment]::GetEnvironmentVariable($script:PowerSavingPlanDataRootEnvVar, 'Process')
  if (-not [string]::IsNullOrWhiteSpace($envValue)) {
    # 提权进程不采用测试覆盖，保证安装版管理员 worker 始终写入当前用户的 LocalAppData。
    if (-not (Test-PowerSavingPlanProcessElevated)) {
      return Resolve-PowerSavingPlanPath -Path $envValue -Label ('环境变量 ' + $script:PowerSavingPlanDataRootEnvVar + ' 指定的数据目录')
    }
  }
  $defaultRoot = Get-PowerSavingPlanDefaultDataRoot
  if (-not [string]::IsNullOrWhiteSpace($ProgramRoot)) {
    # 仅用于提前触发程序目录合法性校验，默认数据目录不随程序目录变化。
    $null = Resolve-PowerSavingPlanPath -Path $ProgramRoot -Label '程序目录'
  }
  return (Resolve-PowerSavingPlanPath -Path $defaultRoot -Label '默认数据目录')
}

function Get-PowerSavingPlanPaths {
  param(
    [Parameter(Mandatory = $true)][string]$ProgramRoot,
    [string]$DataRoot = ''
  )
  $program = Resolve-PowerSavingPlanPath -Path $ProgramRoot -Label '程序目录'
  $data = Get-PowerSavingPlanDataRoot -ExplicitDataRoot $DataRoot -ProgramRoot $program
  $logDir = Join-Path $data 'logs'
  return [pscustomobject]@{
    ProgramRoot = $program
    DataRoot = $data
    SettingsPath = Join-Path $data 'settings.json'
    LinkageSettingsPath = Join-Path $data 'linkage-settings.json'
    LinkageRearmPath = Join-Path $data 'linkage-rearm.request'
    StatePath = Join-Path $data 'state.json'
    SignalPath = Join-Path $data 'show-power-window.request'
    ReadyPath = Join-Path $data 'ui-host.ready'
    ControlMemoryPath = Join-Path $data 'control-memory.json'
    TransactionPath = Join-Path $data 'power-plan-transaction.json'
    StopPath = Join-Path $data 'stop-power-saving.request'
    LogDir = $logDir
    LogPath = Join-Path $logDir 'power-saving.log'
    OldLogPath = Join-Path $logDir 'power-saving.old.log'
    StatusPath = Join-Path $logDir 'current-status.txt'
    NotificationQueueDir = Join-Path $data 'notification-queue'
    NotificationLogPath = Join-Path $logDir 'power-saving.log'
    LogoPath = Join-Path $program 'PowerSavingIcon.png'
    TrayIconPath = Join-Path $program 'PowerTrayIcon.ico'
    AppIconPath = Join-Path $program 'PowerSavingIcon.ico'
    UiLauncherPath = Join-Path $program 'OpenPowerControl.vbs'
    UiHostLauncherPath = Join-Path $program 'StartPowerTray.vbs'
    ExecutablePath = Join-Path $program 'PowerSavingPlan.exe'
  }
}

function Ensure-PowerSavingPlanDirectory {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [string]$Label = '目录'
  )
  $full = Resolve-PowerSavingPlanPath -Path $Path -Label $Label
  if (-not [System.IO.Directory]::Exists($full)) {
    [void][System.IO.Directory]::CreateDirectory($full)
  }
}

function Ensure-PowerSavingPlanParentDirectory {
  param(
    [Parameter(Mandatory = $true)][string]$FilePath,
    [string]$Label = '文件所在目录'
  )
  $full = Resolve-PowerSavingPlanPath -Path $FilePath -Label $Label
  $parent = [System.IO.Path]::GetDirectoryName($full)
  if (-not [string]::IsNullOrWhiteSpace($parent)) {
    Ensure-PowerSavingPlanDirectory -Path $parent -Label $Label
  }
}