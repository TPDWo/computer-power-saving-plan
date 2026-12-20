# InstallMaintenance.ps1
# PowerSavingPlan 安装、修复、卸载共享模块。
# 仅操作当前用户快捷方式和 HKCU 协议注册；不申请管理员权限，不修改电源方案或用户配置。
# 运行状态检查针对用户数据目录（默认 %LocalAppData%\PowerSavingPlan）。

. (Join-Path $PSScriptRoot 'PathConfig.ps1')

$script:PowerSavingProtocolScheme = 'powersavingplan'
$script:PowerSavingProtocolDescription = 'URL:PowerSavingPlan'
$script:PowerSavingShortcutName = 'PowerSavingPlan.lnk'
$script:PowerSavingExecutableName = 'PowerSavingPlan.exe'

function Resolve-PowerSavingProjectRoot {
  param([string]$ProjectRoot)
  if ([string]::IsNullOrWhiteSpace($ProjectRoot)) {
    if ([string]::IsNullOrWhiteSpace($PSScriptRoot)) { throw '无法确定当前项目目录。' }
    $ProjectRoot = $PSScriptRoot
  }
  $full = [System.IO.Path]::GetFullPath($ProjectRoot)
  $trimmed = $full.TrimEnd([char[]]@('\', '/'))
  if ($trimmed.EndsWith(':')) { return $full }
  return $trimmed
}

function Get-PowerSavingStartMenuDirectory {
  $path = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::Programs)
  if ([string]::IsNullOrWhiteSpace($path)) {
    $path = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
  }
  return $path
}

function Get-PowerSavingDesktopDirectory {
  $path = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::Desktop)
  if ([string]::IsNullOrWhiteSpace($path)) {
    $path = Join-Path $env:USERPROFILE 'Desktop'
  }
  return $path
}

function Get-PowerSavingWScriptPath {
  return (Join-Path $env:SystemRoot 'System32\wscript.exe')
}

function Assert-PowerSavingProjectFiles {
  param([Parameter(Mandatory = $true)][string]$ProjectRoot)
  $required = @('PathConfig.ps1', 'PowerControlUi.ps1', 'PowerSavingWorker.ps1', 'OpenPowerControl.vbs', 'StartPowerTray.vbs', 'UiLauncher.ps1', 'PowerSavingIcon.ico')
  $missing = @()
  foreach ($relative in $required) {
    $candidate = Join-Path $ProjectRoot $relative
    if (-not [System.IO.File]::Exists($candidate)) { $missing += $relative }
  }
  if ($missing.Count -gt 0) {
    throw ('项目文件不完整，缺少：' + ($missing -join '、'))
  }
}

function Test-PowerSavingExecutableLauncher {
  param([Parameter(Mandatory = $true)][string]$ProjectRoot)
  return [System.IO.File]::Exists((Join-Path $ProjectRoot $script:PowerSavingExecutableName))
}

function Get-PowerSavingUiLaunchSpec {
  param(
    [Parameter(Mandatory = $true)][string]$ProjectRoot,
    [Parameter(Mandatory = $true)][string]$WScriptPath
  )
  $root = Resolve-PowerSavingProjectRoot -ProjectRoot $ProjectRoot
  $icon = Join-Path $root 'PowerSavingIcon.ico'
  $executable = Join-Path $root $script:PowerSavingExecutableName
  $launcher = Join-Path $root 'OpenPowerControl.vbs'
  if (Test-PowerSavingExecutableLauncher -ProjectRoot $root) {
    return [pscustomobject]@{
      TargetPath = $executable
      Arguments = ''
      WorkingDirectory = $root
      IconLocation = $icon + ',0'
      Description = '打开 PowerSavingPlan 功耗调节窗口'
      WindowStyle = 1
      Mode = 'Executable'
    }
  }
  return [pscustomobject]@{
    TargetPath = $WScriptPath
    Arguments = '"' + $launcher + '"'
    WorkingDirectory = $root
    IconLocation = $icon + ',0'
    Description = '打开 PowerSavingPlan 功耗调节窗口'
    WindowStyle = 1
    Mode = 'VbsFallback'
  }
}

function Get-PowerSavingInstallPaths {
  param(
    [string]$ProjectRoot,
    [string]$StartMenuDirectory,
    [string]$DesktopDirectory,
    [string]$ProtocolRegistryPath,
    [string]$WScriptPath,
    [string]$DataRoot = ''
  )
  $root = Resolve-PowerSavingProjectRoot -ProjectRoot $ProjectRoot
  if ([string]::IsNullOrWhiteSpace($StartMenuDirectory)) { $StartMenuDirectory = Get-PowerSavingStartMenuDirectory }
  if ([string]::IsNullOrWhiteSpace($DesktopDirectory)) { $DesktopDirectory = Get-PowerSavingDesktopDirectory }
  if ([string]::IsNullOrWhiteSpace($ProtocolRegistryPath)) {
    $ProtocolRegistryPath = 'HKCU:\Software\Classes\' + $script:PowerSavingProtocolScheme
  }
  if ([string]::IsNullOrWhiteSpace($WScriptPath)) { $WScriptPath = Get-PowerSavingWScriptPath }
  $dataPaths = Get-PowerSavingPlanPaths -ProgramRoot $root -DataRoot $DataRoot
  return [pscustomobject]@{
    ProjectRoot = $root
    DataRoot = $dataPaths.DataRoot
    StartMenuShortcutPath = Join-Path $StartMenuDirectory $script:PowerSavingShortcutName
    DesktopShortcutPath = Join-Path $DesktopDirectory $script:PowerSavingShortcutName
    ProtocolRegistryPath = $ProtocolRegistryPath
    WScriptPath = $WScriptPath
  }
}

function New-PowerSavingShortcutSpec {
  param(
    [Parameter(Mandatory = $true)][string]$ShortcutPath,
    [Parameter(Mandatory = $true)][string]$ProjectRoot,
    [Parameter(Mandatory = $true)][string]$WScriptPath
  )
  $launch = Get-PowerSavingUiLaunchSpec -ProjectRoot $ProjectRoot -WScriptPath $WScriptPath
  return [pscustomobject]@{
    Path = $ShortcutPath
    TargetPath = $launch.TargetPath
    Arguments = $launch.Arguments
    WorkingDirectory = $launch.WorkingDirectory
    IconLocation = $launch.IconLocation
    Description = $launch.Description
    WindowStyle = $launch.WindowStyle
  }
}

function Get-PowerSavingShortcutSnapshot {
  param([string]$ShortcutPath)
  if ([string]::IsNullOrWhiteSpace($ShortcutPath) -or -not [System.IO.File]::Exists($ShortcutPath)) {
    return [pscustomobject]@{ Exists = $false; TargetPath = ''; Arguments = ''; WorkingDirectory = ''; IconLocation = ''; Description = '' }
  }
  $shell = $null
  $shortcut = $null
  try {
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($ShortcutPath)
    return [pscustomobject]@{
      Exists = $true
      TargetPath = [string]$shortcut.TargetPath
      Arguments = [string]$shortcut.Arguments
      WorkingDirectory = [string]$shortcut.WorkingDirectory
      IconLocation = [string]$shortcut.IconLocation
      Description = [string]$shortcut.Description
    }
  }
  finally {
    foreach ($comObj in @($shortcut, $shell)) {
      if ($null -ne $comObj) {
        try { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($comObj) } catch { }
      }
    }
  }
}

function Test-PowerSavingShortcutOwned {
  param(
    [Parameter(Mandatory = $true)][object]$Snapshot,
    [Parameter(Mandatory = $true)][object]$Spec
  )
  if (-not $Snapshot.Exists) { return $false }
  return ([string]::Equals($Snapshot.TargetPath, $Spec.TargetPath, [System.StringComparison]::OrdinalIgnoreCase) -and
    [string]::Equals($Snapshot.Arguments, $Spec.Arguments, [System.StringComparison]::OrdinalIgnoreCase))
}

function Test-PowerSavingShortcutMatchesSpec {
  param(
    [Parameter(Mandatory = $true)][object]$Snapshot,
    [Parameter(Mandatory = $true)][object]$Spec
  )
  if (-not (Test-PowerSavingShortcutOwned -Snapshot $Snapshot -Spec $Spec)) { return $false }
  # 说明文字仅为提示性质，部分非中文代码页环境写入后会变成问号，不作为安装成败依据。
  return ([string]::Equals($Snapshot.WorkingDirectory, $Spec.WorkingDirectory, [System.StringComparison]::OrdinalIgnoreCase) -and
    [string]::Equals($Snapshot.IconLocation, $Spec.IconLocation, [System.StringComparison]::OrdinalIgnoreCase))
}

function Set-PowerSavingShortcut {
  param(
    [Parameter(Mandatory = $true)][string]$ShortcutPath,
    [Parameter(Mandatory = $true)][string]$ProjectRoot,
    [Parameter(Mandatory = $true)][string]$WScriptPath
  )
  $directory = Split-Path -Parent $ShortcutPath
  if (-not [string]::IsNullOrWhiteSpace($directory) -and -not [System.IO.Directory]::Exists($directory)) {
    [void][System.IO.Directory]::CreateDirectory($directory)
  }

  $spec = New-PowerSavingShortcutSpec -ShortcutPath $ShortcutPath -ProjectRoot $ProjectRoot -WScriptPath $WScriptPath
  $existedBefore = [System.IO.File]::Exists($ShortcutPath)
  $old = $null
  try { $old = Get-PowerSavingShortcutSnapshot -ShortcutPath $ShortcutPath } catch { $old = $null }
  if ($null -ne $old -and (Test-PowerSavingShortcutMatchesSpec -Snapshot $old -Spec $spec)) {
    return [pscustomobject]@{ Path = $ShortcutPath; Action = 'Unchanged'; PreviousArguments = $old.Arguments; Arguments = $spec.Arguments }
  }

  $shell = $null
  $shortcut = $null
  try {
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($ShortcutPath)
    $shortcut.TargetPath = $spec.TargetPath
    $shortcut.Arguments = $spec.Arguments
    $shortcut.WorkingDirectory = $spec.WorkingDirectory
    $shortcut.IconLocation = $spec.IconLocation
    $shortcut.Description = $spec.Description
    $shortcut.WindowStyle = $spec.WindowStyle
    $shortcut.Save()
  }
  finally {
    foreach ($comObj in @($shortcut, $shell)) {
      if ($null -ne $comObj) {
        try { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($comObj) } catch { }
      }
    }
  }

  $written = Get-PowerSavingShortcutSnapshot -ShortcutPath $ShortcutPath
  if (-not (Test-PowerSavingShortcutMatchesSpec -Snapshot $written -Spec $spec)) {
    $diff = @()
    foreach ($field in @('TargetPath', 'Arguments', 'WorkingDirectory', 'IconLocation', 'Description')) {
      $expectedValue = [string]$spec.$field
      $actualValue = [string]$written.$field
      if (-not [string]::Equals($expectedValue, $actualValue, [System.StringComparison]::OrdinalIgnoreCase)) {
        $diff += ($field + '：期望=[' + [Uri]::EscapeDataString($expectedValue) + '] 实际=[' + [Uri]::EscapeDataString($actualValue) + ']')
      }
    }
    throw ("写入快捷方式后校验失败：$ShortcutPath。" + ($diff -join '；'))
  }
  $action = 'Updated'
  if (-not $existedBefore) { $action = 'Created' }
  $previousArguments = ''
  if ($null -ne $old) { $previousArguments = $old.Arguments }
  return [pscustomobject]@{ Path = $ShortcutPath; Action = $action; PreviousArguments = $previousArguments; Arguments = $spec.Arguments }
}

function Get-PowerSavingProtocolSnapshot {
  param([string]$RegistryPath)
  $snapshot = [pscustomobject]@{
    Exists = $false
    Description = ''
    UrlProtocolExists = $false
    UrlProtocolValue = ''
    DefaultIcon = ''
    Command = ''
  }
  if ([string]::IsNullOrWhiteSpace($RegistryPath) -or -not (Test-Path -LiteralPath $RegistryPath)) {
    return $snapshot
  }
  $snapshot.Exists = $true
  $key = Get-Item -LiteralPath $RegistryPath -ErrorAction Stop
  $snapshot.Description = [string]$key.GetValue('', '')
  $valueNames = @($key.GetValueNames())
  $snapshot.UrlProtocolExists = $valueNames -contains 'URL Protocol'
  if ($snapshot.UrlProtocolExists) { $snapshot.UrlProtocolValue = [string]$key.GetValue('URL Protocol', '') }
  try {
    $iconKey = Get-Item -LiteralPath ($RegistryPath + '\DefaultIcon') -ErrorAction Stop
    $snapshot.DefaultIcon = [string]$iconKey.GetValue('', '')
  }
  catch { }
  try {
    $commandKey = Get-Item -LiteralPath ($RegistryPath + '\shell\open\command') -ErrorAction Stop
    $snapshot.Command = [string]$commandKey.GetValue('', '')
  }
  catch { }
  return $snapshot
}

function Get-PowerSavingProtocolExpectedValues {
  param(
    [Parameter(Mandatory = $true)][string]$ProjectRoot,
    [Parameter(Mandatory = $true)][string]$WScriptPath
  )
  $launch = Get-PowerSavingUiLaunchSpec -ProjectRoot $ProjectRoot -WScriptPath $WScriptPath
  $icon = Join-Path $ProjectRoot 'PowerSavingIcon.ico'
  if ($launch.Mode -eq 'Executable') {
    $command = '"' + $launch.TargetPath + '" "%1"'
  }
  else {
    $launcher = Join-Path $ProjectRoot 'OpenPowerControl.vbs'
    $command = '"' + $WScriptPath + '" "' + $launcher + '" "%1"'
  }
  return [pscustomobject]@{
    Description = $script:PowerSavingProtocolDescription
    DefaultIcon = '"' + $icon + '"'
    Command = $command
  }
}

function Set-PowerSavingProtocol {
  param(
    [Parameter(Mandatory = $true)][string]$RegistryPath,
    [Parameter(Mandatory = $true)][string]$ProjectRoot,
    [Parameter(Mandatory = $true)][string]$WScriptPath
  )
  if ([string]::IsNullOrWhiteSpace($RegistryPath)) { throw '协议注册表路径不能为空。' }
  $old = Get-PowerSavingProtocolSnapshot -RegistryPath $RegistryPath
  $expected = Get-PowerSavingProtocolExpectedValues -ProjectRoot $ProjectRoot -WScriptPath $WScriptPath
  $alreadyMatches = ($old.Exists -and
    [string]::Equals($old.Description, $expected.Description, [System.StringComparison]::Ordinal) -and
    $old.UrlProtocolExists -and $old.UrlProtocolValue -eq '' -and
    [string]::Equals($old.DefaultIcon, $expected.DefaultIcon, [System.StringComparison]::OrdinalIgnoreCase) -and
    [string]::Equals($old.Command, $expected.Command, [System.StringComparison]::OrdinalIgnoreCase))
  if ($alreadyMatches) {
    return [pscustomobject]@{
      RegistryPath = $RegistryPath
      Action = 'Unchanged'
      PreviousExists = $true
      PreviousCommand = $old.Command
      Command = $expected.Command
    }
  }

  New-Item -Path $RegistryPath -Force | Out-Null
  Set-Item -LiteralPath $RegistryPath -Value $expected.Description
  New-ItemProperty -Path $RegistryPath -Name 'URL Protocol' -Value '' -PropertyType String -Force | Out-Null
  $iconKey = $RegistryPath + '\DefaultIcon'
  New-Item -Path $iconKey -Force | Out-Null
  Set-Item -LiteralPath $iconKey -Value $expected.DefaultIcon
  $commandKey = $RegistryPath + '\shell\open\command'
  New-Item -Path $commandKey -Force | Out-Null
  Set-Item -LiteralPath $commandKey -Value $expected.Command

  $written = Get-PowerSavingProtocolSnapshot -RegistryPath $RegistryPath
  if (-not $written.Exists -or -not $written.UrlProtocolExists -or
      -not [string]::Equals($written.Description, $expected.Description, [System.StringComparison]::Ordinal) -or
      -not [string]::Equals($written.DefaultIcon, $expected.DefaultIcon, [System.StringComparison]::OrdinalIgnoreCase) -or
      -not [string]::Equals($written.Command, $expected.Command, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "写入协议注册后校验失败：$RegistryPath"
  }
  $action = 'Updated'
  if (-not $old.Exists) { $action = 'Created' }
  return [pscustomobject]@{
    RegistryPath = $RegistryPath
    Action = $action
    PreviousExists = $old.Exists
    PreviousCommand = $old.Command
    Command = $expected.Command
  }
}

function Remove-PowerSavingShortcutIfOwned {
  param(
    [Parameter(Mandatory = $true)][string]$ShortcutPath,
    [Parameter(Mandatory = $true)][string]$ProjectRoot,
    [Parameter(Mandatory = $true)][string]$WScriptPath
  )
  if ([string]::IsNullOrWhiteSpace($ShortcutPath) -or -not [System.IO.File]::Exists($ShortcutPath)) {
    return [pscustomobject]@{ Path = $ShortcutPath; Action = 'Missing'; ExistingArguments = '' }
  }
  try {
    $snapshot = Get-PowerSavingShortcutSnapshot -ShortcutPath $ShortcutPath
  }
  catch {
    return [pscustomobject]@{ Path = $ShortcutPath; Action = 'RetainedUnreadable'; ExistingArguments = '' }
  }
  $spec = New-PowerSavingShortcutSpec -ShortcutPath $ShortcutPath -ProjectRoot $ProjectRoot -WScriptPath $WScriptPath
  if (Test-PowerSavingShortcutOwned -Snapshot $snapshot -Spec $spec) {
    Remove-Item -LiteralPath $ShortcutPath -Force
    return [pscustomobject]@{ Path = $ShortcutPath; Action = 'Removed'; ExistingArguments = $snapshot.Arguments }
  }
  return [pscustomobject]@{ Path = $ShortcutPath; Action = 'RetainedOtherOwner'; ExistingArguments = $snapshot.Arguments }
}

function Remove-PowerSavingProtocolIfOwned {
  param(
    [Parameter(Mandatory = $true)][string]$RegistryPath,
    [Parameter(Mandatory = $true)][string]$ProjectRoot,
    [Parameter(Mandatory = $true)][string]$WScriptPath
  )
  $snapshot = Get-PowerSavingProtocolSnapshot -RegistryPath $RegistryPath
  $expected = Get-PowerSavingProtocolExpectedValues -ProjectRoot $ProjectRoot -WScriptPath $WScriptPath
  if (-not $snapshot.Exists) {
    return [pscustomobject]@{ RegistryPath = $RegistryPath; Action = 'Missing'; ExistingCommand = ''; ExpectedCommand = $expected.Command }
  }
  if (-not [string]::Equals($snapshot.Command.Trim(), $expected.Command, [System.StringComparison]::OrdinalIgnoreCase)) {
    return [pscustomobject]@{ RegistryPath = $RegistryPath; Action = 'RetainedOtherOwner'; ExistingCommand = $snapshot.Command; ExpectedCommand = $expected.Command }
  }
  Remove-Item -LiteralPath $RegistryPath -Recurse -Force
  return [pscustomobject]@{ RegistryPath = $RegistryPath; Action = 'Removed'; ExistingCommand = $snapshot.Command; ExpectedCommand = $expected.Command }
}

function Assert-PowerSavingNotRunning {
  param(
    [Parameter(Mandatory = $true)][string]$ProjectRoot,
    [string]$DataRoot = ''
  )
  $dataPaths = Get-PowerSavingPlanPaths -ProgramRoot $ProjectRoot -DataRoot $DataRoot
  $runtimeFiles = @(
    $dataPaths.StatePath,
    $dataPaths.TransactionPath
  )
  $existing = @()
  foreach ($file in $runtimeFiles) {
    if (Test-Path -LiteralPath $file) { $existing += (Split-Path -Leaf $file) }
  }
  if ($existing.Count -gt 0) {
    throw ('检测到用户数据目录仍存在 ' + ($existing -join '、') + '（' + $dataPaths.DataRoot + '）。请先手动执行 PowerSavingPlan.exe -Off 停止动态省电并恢复原方案，再运行卸载程序；本脚本不会自动停止省电或修改电源方案。未修改任何快捷方式或协议注册。')
  }
}

function Invoke-PowerSavingIntegration {
  param(
    [ValidateSet('Install', 'Repair')][string]$Mode = 'Install',
    [string]$ProjectRoot,
    [string]$StartMenuDirectory,
    [string]$DesktopDirectory,
    [string]$ProtocolRegistryPath,
    [string]$WScriptPath,
    [string]$DataRoot = '',
    [switch]$DesktopShortcut
  )
  $paths = Get-PowerSavingInstallPaths -ProjectRoot $ProjectRoot -StartMenuDirectory $StartMenuDirectory -DesktopDirectory $DesktopDirectory -ProtocolRegistryPath $ProtocolRegistryPath -WScriptPath $WScriptPath -DataRoot $DataRoot
  Assert-PowerSavingProjectFiles -ProjectRoot $paths.ProjectRoot

  $shortcutResults = New-Object System.Collections.Generic.List[object]
  [void]$shortcutResults.Add((Set-PowerSavingShortcut -ShortcutPath $paths.StartMenuShortcutPath -ProjectRoot $paths.ProjectRoot -WScriptPath $paths.WScriptPath))
  if ($DesktopShortcut) {
    [void]$shortcutResults.Add((Set-PowerSavingShortcut -ShortcutPath $paths.DesktopShortcutPath -ProjectRoot $paths.ProjectRoot -WScriptPath $paths.WScriptPath))
  }
  $protocolResult = Set-PowerSavingProtocol -RegistryPath $paths.ProtocolRegistryPath -ProjectRoot $paths.ProjectRoot -WScriptPath $paths.WScriptPath

  return [pscustomobject]@{
    Mode = $Mode
    ProjectRoot = $paths.ProjectRoot
    DataRoot = $paths.DataRoot
    DesktopShortcutRequested = [bool]$DesktopShortcut
    Shortcuts = $shortcutResults.ToArray()
    Protocol = $protocolResult
  }
}

function Invoke-PowerSavingUninstall {
  param(
    [string]$ProjectRoot,
    [string]$StartMenuDirectory,
    [string]$DesktopDirectory,
    [string]$ProtocolRegistryPath,
    [string]$WScriptPath,
    [string]$DataRoot = ''
  )
  $paths = Get-PowerSavingInstallPaths -ProjectRoot $ProjectRoot -StartMenuDirectory $StartMenuDirectory -DesktopDirectory $DesktopDirectory -ProtocolRegistryPath $ProtocolRegistryPath -WScriptPath $WScriptPath -DataRoot $DataRoot
  Assert-PowerSavingNotRunning -ProjectRoot $paths.ProjectRoot -DataRoot $paths.DataRoot

  $shortcutResults = New-Object System.Collections.Generic.List[object]
  [void]$shortcutResults.Add((Remove-PowerSavingShortcutIfOwned -ShortcutPath $paths.StartMenuShortcutPath -ProjectRoot $paths.ProjectRoot -WScriptPath $paths.WScriptPath))
  [void]$shortcutResults.Add((Remove-PowerSavingShortcutIfOwned -ShortcutPath $paths.DesktopShortcutPath -ProjectRoot $paths.ProjectRoot -WScriptPath $paths.WScriptPath))
  $protocolResult = Remove-PowerSavingProtocolIfOwned -RegistryPath $paths.ProtocolRegistryPath -ProjectRoot $paths.ProjectRoot -WScriptPath $paths.WScriptPath

  return [pscustomobject]@{
    Mode = 'Uninstall'
    ProjectRoot = $paths.ProjectRoot
    DataRoot = $paths.DataRoot
    Shortcuts = $shortcutResults.ToArray()
    Protocol = $protocolResult
  }
}

function Write-PowerSavingProtocolSummary {
  param([string]$Label, [object]$Result)
  if ($null -eq $Result) { return }
  $protocolLabel = '已是最新'
  if ($Result.Action -eq 'Created') { $protocolLabel = '新注册' }
  elseif ($Result.Action -eq 'Updated') { $protocolLabel = '已更新' }
  elseif ($Result.Action -eq 'Removed') { $protocolLabel = '已删除' }
  elseif ($Result.Action -eq 'Missing') { $protocolLabel = '不存在' }
  elseif ($Result.Action -eq 'RetainedOtherOwner') { $protocolLabel = '由其他程序接管，已保留' }
  if ($Result.Action -eq 'Removed' -or $Result.Action -eq 'Missing' -or $Result.Action -eq 'RetainedOtherOwner') {
    Write-Output ($Label + ' ' + $protocolLabel + '：' + $Result.RegistryPath)
  }
  else {
    Write-Output ($Label + ' ' + $protocolLabel + '：' + $Result.Command)
  }
  if ($Result.PreviousExists -and $Result.Action -eq 'Updated' -and -not [string]::IsNullOrWhiteSpace($Result.PreviousCommand)) {
    Write-Output ($Label + ' 原指向：' + $Result.PreviousCommand)
  }
}

function Write-PowerSavingIntegrationSummary {
  param([Parameter(Mandatory = $true)][object]$Result)
  if ($Result.Mode -eq 'Uninstall') {
    Write-Output ('卸载完成：仅清理指向当前程序的快捷方式和协议注册（' + $Result.ProjectRoot + '）。')
    foreach ($shortcut in $Result.Shortcuts) {
      switch ($shortcut.Action) {
        'Removed' { Write-Output ('已删除快捷方式：' + $shortcut.Path) }
        'Missing' { Write-Output ('快捷方式不存在：' + $shortcut.Path) }
        'RetainedOtherOwner' { Write-Output ('保留快捷方式（指向其他位置）：' + $shortcut.Path + ' -> ' + $shortcut.ExistingArguments) }
        'RetainedUnreadable' { Write-Output ('保留无法读取的快捷方式：' + $shortcut.Path) }
      }
    }
    switch ($Result.Protocol.Action) {
      'Removed' { Write-Output ('已删除协议注册：' + $Result.Protocol.RegistryPath) }
      'Missing' { Write-Output ('协议注册不存在：' + $Result.Protocol.RegistryPath) }
      'RetainedOtherOwner' { Write-Output ('保留协议注册（指向其他位置）：' + $Result.Protocol.ExistingCommand) }
    }
    Write-Output ('未删除程序文件、用户数据目录（' + $Result.DataRoot + '）中的配置、日志或其他用户数据，也未修改电源方案。')
    return
  }

  $label = '安装'
  if ($Result.Mode -eq 'Repair') { $label = '修复' }
  Write-Output ($label + '完成：当前程序 ' + $Result.ProjectRoot)
  foreach ($shortcut in $Result.Shortcuts) {
    switch ($shortcut.Action) {
      'Created' { Write-Output ('已创建快捷方式：' + $shortcut.Path) }
      'Updated' { Write-Output ('已更新快捷方式：' + $shortcut.Path + '（原指向：' + $shortcut.PreviousArguments + '）') }
      'Unchanged' { Write-Output ('快捷方式已是最新：' + $shortcut.Path) }
    }
  }
  Write-PowerSavingProtocolSummary -Label ('协议 ' + $script:PowerSavingProtocolScheme) -Result $Result.Protocol
  Write-Output ('用户数据目录：' + $Result.DataRoot)
  Write-Output '未修改电源方案或用户配置。'
}