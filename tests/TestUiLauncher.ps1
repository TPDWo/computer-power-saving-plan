# 测试UiLauncher.ps1
# 验证两个 VBS 按自身目录解析项目路径、启动参数正确，以及普通权限启动顺序和
# 禁用管理员 wscript 回退的静态边界。使用临时目录和桩脚本，不启动真实界面或电源操作。

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot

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

function Assert-Throws {
  param([scriptblock]$Action, [string]$Message)
  $thrown = $false
  try { & $Action } catch { $thrown = $true }
  if (-not $thrown) {
    $script:testFailures.Add($Message)
    Write-Output ('失败：' + $Message)
  }
  else {
    Write-Output ('通过：' + $Message)
  }
}

. (Join-Path $projectRoot 'UiLauncher.ps1')

$tempDir = Join-Path $env:TEMP ('PowerSavingPlanUiLauncherTest_' + [guid]::NewGuid().ToString('N'))

try {
  New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
  Set-Content -LiteralPath (Join-Path $tempDir 'same_dir_marker.txt') -Value 'marker' -Encoding ASCII

  # 1. 普通权限启动顺序固定：先桌面 Shell，再当前用户最低权限任务，不含直接回退
  Assert-Equal ((Get-UserUiLaunchCandidates) -join ',') 'Explorer,ScheduledTask' '普通权限启动候选顺序正确'
  $launcherPath = Join-Path $tempDir 'StartPowerTray.vbs'
  Set-Content -LiteralPath $launcherPath -Value "' stub" -Encoding ASCII

  $script:explorerCalls = 0
  $script:taskCalls = 0
  $script:explorerShouldFail = $false
  $script:taskShouldFail = $false

  function Start-ExplorerUiProcess {
    param([string]$LauncherPath)
    $script:explorerCalls += 1
    if ($script:explorerShouldFail) { throw '模拟 explorer 启动失败' }
    return $true
  }

  function Start-LimitedTaskUiProcess {
    param(
      [string]$LauncherPath,
      [string]$ProjectRoot,
      [string]$Description = '',
      [string]$WScriptPath = '',
      [string]$TaskNamePrefix = ''
    )
    $script:taskCalls += 1
    if ($script:taskShouldFail) { throw '模拟任务计划启动失败' }
    return $true
  }

  $method1 = Start-UserUiProcess -LauncherPath $launcherPath -ProjectRoot $tempDir -Description '测试托盘'
  Assert-Equal $method1 'Explorer' 'explorer 成功时使用普通桌面 Shell 启动'
  Assert-Equal $script:explorerCalls 1 'explorer 成功时只尝试一次'
  Assert-Equal $script:taskCalls 0 'explorer 成功时不调用任务计划回退'

  $script:explorerCalls = 0
  $script:taskCalls = 0
  $script:explorerShouldFail = $true
  $method2 = Start-UserUiProcess -LauncherPath $launcherPath -ProjectRoot $tempDir -Description '测试托盘'
  Assert-Equal $method2 'ScheduledTask' 'explorer 失败后使用当前用户最低权限任务计划'
  Assert-Equal $script:explorerCalls 1 '任务计划回退前先尝试 explorer'
  Assert-Equal $script:taskCalls 1 '任务计划回退只尝试一次'

  $script:explorerCalls = 0
  $script:taskCalls = 0
  $script:explorerShouldFail = $true
  $script:taskShouldFail = $true
  $caughtMessage = ''
  try { Start-UserUiProcess -LauncherPath $launcherPath -ProjectRoot $tempDir -Description '测试托盘' | Out-Null }
  catch { $caughtMessage = $_.Exception.Message }
  Assert-True ($caughtMessage -match '已拒绝从提权进程直接启动界面') '两种安全方式都失败时拒绝回退为管理员直接启动'
  Assert-Equal $script:taskCalls 1 '两种方式都失败时只尝试各自一次'

  Assert-Throws { Start-UserUiProcess -LauncherPath (Join-Path $tempDir '不存在.vbs') -ProjectRoot $tempDir } '启动器不存在时明确失败'

  # 2. 静态检查：worker 和界面入口不再直接启动管理员 wscript，并能识别提权进程
  $batterySource = [System.IO.File]::ReadAllText((Join-Path $projectRoot 'PowerSavingWorker.ps1'), [System.Text.Encoding]::UTF8)
  $uiSource = [System.IO.File]::ReadAllText((Join-Path $projectRoot 'PowerControlUi.ps1'), [System.Text.Encoding]::UTF8)
  $settingsSource = [System.IO.File]::ReadAllText((Join-Path $projectRoot 'SettingsValidation.ps1'), [System.Text.Encoding]::UTF8)
  $launchSource = [System.IO.File]::ReadAllText((Join-Path $projectRoot 'UiLauncher.ps1'), [System.Text.Encoding]::UTF8)
  Assert-True ($batterySource.Contains(". (Join-Path `$PSScriptRoot 'UiLauncher.ps1')")) 'worker 脚本加载界面启动模块'
  Assert-True ($batterySource.Contains('Start-UserUiProcess -LauncherPath $UiHostLauncherPath')) 'worker 托盘入口使用统一普通权限启动 helper'
  Assert-True (-not $batterySource.Contains('Start-Process -FilePath "$env:SystemRoot\System32\wscript.exe"')) 'worker 脚本不再保留直接 wscript 管理员回退'
  Assert-True ($uiSource.Contains('-not $StatusProbe -and -not $TrayMenuProbe -and (Test-ProcessElevated)')) '界面入口检测管理员权限并避免重复重拉'
  Assert-True ($uiSource.Contains('Start-UserUiProcess -LauncherPath $deElevatedLauncher')) '管理员启动界面时通过普通权限 helper 重拉'
  Assert-True ($launchSource.Contains('$definition.Principal.RunLevel = 0')) '任务计划回退明确使用最低权限'
  Assert-True ($launchSource.Contains('$definition.Principal.LogonType = 3')) '任务计划回退使用当前用户交互式令牌'
  Assert-True ($launchSource.Contains('DisallowStartIfOnBatteries = $false')) '任务计划回退不因电池供电拒绝启动'
  Assert-True ($launchSource.Contains('DeleteTask')) '任务计划回退在 finally 中删除临时任务'
  Assert-True (-not ($launchSource -match 'Start-Process[^\r\n]*wscript\.exe')) '界面启动模块不直接以管理员进程启动 wscript.exe'
  Assert-True ($uiSource.Contains("`$hostExitMenuItem.Text = '关闭程序'")) '托盘右键菜单提供关闭程序入口'
  Assert-True ($uiSource.Contains('[void]$script:HostTrayMenu.Items.Add($hostExitMenuItem)')) '关闭程序入口实际加入托盘菜单'
  Assert-True ($uiSource.Contains('$StopPath = $AppPaths.StopPath')) '界面脚本解析停止请求路径'
  Assert-True ($uiSource.Contains('Request-PowerSavingWorkerStop -StatePath $StatePath -StopPath $StopPath')) '关闭程序时调用受控的停止请求 helper'
  Assert-True ($settingsSource.Contains('function Request-PowerSavingWorkerStop')) '停止请求 helper 已实现'
  Assert-True ($settingsSource.Contains('Test-PowerSettingsWorkerAlive -State $state -NowUtc $NowUtc')) '停止请求只发给确认存活的后台 worker'
  Assert-True ($settingsSource.Contains('Write-AtomicTextFile -Path $StopPath -Content ''stop''')) '停止请求 helper 写入原子停止标记'

  # 3. 两个 VBS 均为 UTF-16 LE BOM，且不写死旧路径
  $vbsNames = @('OpenPowerControl.vbs', 'StartPowerTray.vbs')
  foreach ($vbsName in $vbsNames) {
    $fullPath = Join-Path $projectRoot $vbsName
    $bytes = [System.IO.File]::ReadAllBytes($fullPath)
    Assert-True ($bytes.Length -gt 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) ($vbsName + ' 为 UTF-16 LE BOM')
    $vbsText = [System.Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2)
    Assert-True (-not ($vbsText -match '[A-Za-z]:\\')) ($vbsName + ' 不包含写死的盘符路径')
    Assert-True ($vbsText.Contains('WScript.ScriptFullName')) ($vbsName + ' 使用自身脚本完整路径定位目录')
    Assert-True ($vbsText.Contains('fso.BuildPath')) ($vbsName + ' 通过 FileSystemObject 拼出同目录脚本路径')
    Assert-True ($vbsText.Contains('PowerControlUi.ps1')) ($vbsName + ' 指向同目录 PowerControlUi.ps1')
  }

  # 4. 把 VBS 复制到含中文和空格的临时路径，用桩脚本验证实际解析到同目录
  $stubScript = @'
param(
  [string]$ProtocolUri,
  [switch]$ValidateOnly,
  [switch]$TrayHost,
  [switch]$ShowRequest,
  [switch]$ShowOnStart,
  [switch]$UiLaunchRequested
)
$base = $PSScriptRoot
$flag = if ($ShowRequest) { 'ShowRequest' } elseif ($TrayHost) { 'TrayHost' } else { 'None' }
$payload = 'Path=' + $PSCommandPath + "`nFlag=" + $flag + "`nUiLaunchRequested=" + [string][bool]$UiLaunchRequested
[System.IO.File]::WriteAllText((Join-Path $base 'resolved.txt'), $payload, (New-Object System.Text.UTF8Encoding($false)))
'@
  Set-Content -LiteralPath (Join-Path $tempDir 'PowerControlUi.ps1') -Value $stubScript -Encoding UTF8

  foreach ($vbsPair in @(
    @{ Name = 'OpenPowerControl.vbs'; ExpectedFlag = 'ShowRequest' },
    @{ Name = 'StartPowerTray.vbs'; ExpectedFlag = 'TrayHost' }
  )) {
    $tempVbs = Join-Path $tempDir $vbsPair.Name
    Copy-Item -LiteralPath (Join-Path $projectRoot $vbsPair.Name) -Destination $tempVbs -Force
    $resolvedPath = Join-Path $tempDir 'resolved.txt'
    if (Test-Path -LiteralPath $resolvedPath) { Remove-Item -LiteralPath $resolvedPath -Force }
    $cscript = Join-Path $env:SystemRoot 'System32\cscript.exe'
    $cscriptArgs = '//nologo "' + $tempVbs + '"'
    $launcherProcess = Start-Process -FilePath $cscript -ArgumentList $cscriptArgs -WindowStyle Hidden -PassThru
    [void]$launcherProcess.WaitForExit(5000)
    $waitDeadline = (Get-Date).AddSeconds(15)
    while (-not (Test-Path -LiteralPath $resolvedPath) -and (Get-Date) -lt $waitDeadline) { Start-Sleep -Milliseconds 100 }
    Assert-True (Test-Path -LiteralPath $resolvedPath) ($vbsPair.Name + ' 能启动同目录桩脚本')
    if (Test-Path -LiteralPath $resolvedPath) {
      $resolvedText = [System.IO.File]::ReadAllText($resolvedPath, [System.Text.Encoding]::UTF8)
      $pathLine = ($resolvedText -split "`n" | Where-Object { $_ -like 'Path=*' } | Select-Object -First 1)
      if ($null -ne $pathLine) { $pathLine = $pathLine.Substring(5).Trim() }
      # 临时目录在部分环境（如 CI 的 RUNNER~1）会以 8.3 短名出现，回读可能是长名，
      # 因此不比较字符串，而是用同目录标记文件确认解析到了同一目录。
      $sameDirectory = $false
      if (-not [string]::IsNullOrWhiteSpace($pathLine)) {
        $resolvedDirectory = [System.IO.Path]::GetDirectoryName($pathLine)
        $sameDirectory = ([System.IO.Path]::GetFileName($pathLine) -eq 'PowerControlUi.ps1') -and
          (-not [string]::IsNullOrWhiteSpace($resolvedDirectory)) -and
          (Test-Path -LiteralPath (Join-Path $resolvedDirectory 'same_dir_marker.txt'))
      }
      Assert-True $sameDirectory ($vbsPair.Name + ' 解析到临时同目录绝对路径')
      Assert-True ($resolvedText.Contains('Flag=' + $vbsPair.ExpectedFlag)) ($vbsPair.Name + ' 传入预期入口参数')
      Assert-True ($resolvedText.Contains('UiLaunchRequested=True')) ($vbsPair.Name + ' 传入界面重拉标记以避免提权循环')
    }
  }
}
finally {
  if (Test-Path -LiteralPath $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Output ('完成，共 ' + $script:testFailures.Count + ' 项失败。')
if ($script:testFailures.Count -gt 0) { exit 1 }
