# UiLauncher.ps1
# 托盘和调节界面必须以普通用户权限启动；管理员 worker 不得直接回退为启动管理员界面。

function Test-ProcessElevated {
  try {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  }
  catch {
    return $false
  }
}

function Get-UserUiLaunchCandidates {
  return @('Explorer', 'ScheduledTask')
}

function Start-ExplorerUiProcess {
  param(
    [Parameter(Mandatory = $true)][string]$LauncherPath
  )
  Start-Process -FilePath "$env:SystemRoot\explorer.exe" -ArgumentList ('"' + $LauncherPath + '"') | Out-Null
  return $true
}

function Start-LimitedTaskUiProcess {
  param(
    [Parameter(Mandatory = $true)][string]$LauncherPath,
    [Parameter(Mandatory = $true)][string]$ProjectRoot,
    [string]$Description = 'PowerSavingPlan 界面',
    [string]$WScriptPath = "$env:SystemRoot\System32\wscript.exe",
    [string]$TaskNamePrefix = 'PowerSavingPlan-Ui'
  )

  if ([string]::IsNullOrWhiteSpace($WScriptPath)) {
    $WScriptPath = "$env:SystemRoot\System32\wscript.exe"
  }
  $service = $null
  $rootFolder = $null
  $taskName = $TaskNamePrefix + '-' + [guid]::NewGuid().ToString('N')
  $registered = $false

  try {
    $service = New-Object -ComObject Schedule.Service
    $service.Connect()
    $rootFolder = $service.GetFolder('\')
    $currentUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name

    $definition = $service.NewTask(0)
    $definition.RegistrationInfo.Description = $Description
    $definition.Principal.UserId = $currentUser
    # 3 = TASK_LOGON_INTERACTIVE_TOKEN；0 = TASK_RUNLEVEL_LUA（最低权限，不提权）。
    $definition.Principal.LogonType = 3
    $definition.Principal.RunLevel = 0
    $definition.Settings.Enabled = $true
    $definition.Settings.Hidden = $true
    $definition.Settings.AllowDemandStart = $true
    $definition.Settings.DisallowStartIfOnBatteries = $false
    $definition.Settings.StopIfGoingOnBatteries = $false
    $definition.Settings.ExecutionTimeLimit = 'PT1M'

    # 0 = TASK_ACTION_EXEC。
    $action = $definition.Actions.Create(0)
    $action.Path = $WScriptPath
    $action.Arguments = '"' + $LauncherPath + '"'
    $action.WorkingDirectory = $ProjectRoot

    # 6 = TASK_CREATE_OR_UPDATE；交互式令牌、最低权限，不保存密码。
    [void]$rootFolder.RegisterTaskDefinition($taskName, $definition, 6, $currentUser, $null, 3, $null)
    $registered = $true
    $task = $rootFolder.GetTask($taskName)
    [void]$task.Run($null)
    Start-Sleep -Milliseconds 600
    return $true
  }
  catch {
    throw "通过当前用户最低权限任务计划启动界面失败：$($_.Exception.Message)"
  }
  finally {
    if ($registered -and $null -ne $rootFolder) {
      try { $rootFolder.DeleteTask($taskName, 0) } catch { }
    }
  }
}

function Start-UserUiProcess {
  param(
    [Parameter(Mandatory = $true)][string]$LauncherPath,
    [string]$ProjectRoot,
    [string]$Description = 'PowerSavingPlan 界面',
    [string]$WScriptPath = "$env:SystemRoot\System32\wscript.exe"
  )

  if ([string]::IsNullOrWhiteSpace($ProjectRoot)) {
    $ProjectRoot = Split-Path -Parent $LauncherPath
  }
  if (-not [System.IO.File]::Exists($LauncherPath)) {
    throw "找不到界面启动器：$LauncherPath"
  }

  $errors = New-Object System.Collections.Generic.List[string]
  foreach ($candidate in Get-UserUiLaunchCandidates) {
    try {
      if ($candidate -eq 'Explorer') {
        if (Start-ExplorerUiProcess -LauncherPath $LauncherPath) { return 'Explorer' }
        [void]$errors.Add('Explorer：未启动')
      }
      elseif ($candidate -eq 'ScheduledTask') {
        if (Start-LimitedTaskUiProcess -LauncherPath $LauncherPath -ProjectRoot $ProjectRoot -Description $Description -WScriptPath $WScriptPath) {
          return 'ScheduledTask'
        }
        [void]$errors.Add('ScheduledTask：未启动')
      }
    }
    catch {
      [void]$errors.Add($candidate + '：' + $_.Exception.Message)
    }
  }

  throw ('无法以普通权限启动界面，已拒绝从提权进程直接启动界面。尝试结果：' + ($errors -join '；'))
}
