# TestLauncher.ps1
# 将启动器编译到临时目录，并用临时桩脚本验证：
# -On / -Off 参数与退出码传递、无参数打开界面、协议 URI 打开界面、非法参数和缺失脚本返回码；
# 不触碰正式程序目录、正式用户数据目录或真实电源方案。

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('PowerSavingPlanLauncherTest_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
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

function Wait-OutputFile {
  param([string]$Path, [int]$TimeoutMilliseconds = 8000)
  $deadline = (Get-Date).AddMilliseconds($TimeoutMilliseconds)
  while (-not (Test-Path -LiteralPath $Path) -and (Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 80
  }
  return (Test-Path -LiteralPath $Path)
}

try {
  $exePath = Join-Path $tempRoot 'PowerSavingPlan.exe'
  & (Join-Path $projectRoot 'build\BuildLauncher.ps1') -OutputPath $exePath | Out-Null
  Assert-True (Test-Path -LiteralPath $exePath) '启动器编译输出存在'
  $versionInfo = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($exePath)
  Assert-Equal ([string]$versionInfo.FileVersion) '1.0.2.0' '启动器文件版本为 1.0.2.0'
  Assert-Equal ([string]$versionInfo.ProductVersion) '1.0.2' '启动器产品版本为 1.0.2'
  Assert-Equal ([string]$versionInfo.ProductName) 'PowerSavingPlan' '启动器产品名为 PowerSavingPlan'

  $outputPath = Join-Path $tempRoot 'launcher-output.txt'
  $env:LAUNCHER_TEST_OUTPUT = $outputPath
  $stubWorker = @'
param([switch]$On, [switch]$Off)
$text = 'Mode=Worker;On=' + [bool]$On + ';Off=' + [bool]$Off + ';Args=' + ($args -join ',')
[System.IO.File]::WriteAllText($env:LAUNCHER_TEST_OUTPUT, $text, (New-Object System.Text.UTF8Encoding($false)))
exit 7
'@
  $stubUi = @'
param([string]$ProtocolUri, [switch]$ShowRequest, [switch]$UiLaunchRequested)
$text = 'Mode=UI;ShowRequest=' + [bool]$ShowRequest + ';UiLaunchRequested=' + [bool]$UiLaunchRequested + ';ProtocolUri=' + $ProtocolUri
[System.IO.File]::WriteAllText($env:LAUNCHER_TEST_OUTPUT, $text, (New-Object System.Text.UTF8Encoding($false)))
exit 0
'@
  $workerPath = Join-Path $tempRoot 'PowerSavingWorker.ps1'
  $uiPath = Join-Path $tempRoot 'PowerControlUi.ps1'
  [System.IO.File]::WriteAllText($workerPath, $stubWorker, (New-Object System.Text.UTF8Encoding($true)))
  [System.IO.File]::WriteAllText($uiPath, $stubUi, (New-Object System.Text.UTF8Encoding($true)))

  # 1. -On 等待脚本并返回脚本退出码
  if (Test-Path -LiteralPath $outputPath) { Remove-Item -LiteralPath $outputPath -Force }
  $procOn = Start-Process -FilePath $exePath -ArgumentList '-On' -PassThru -Wait -WindowStyle Hidden
  Assert-True (Test-Path -LiteralPath $outputPath) '-On 触发同目录 PowerShell 脚本'
  $textOn = if (Test-Path -LiteralPath $outputPath) { [System.IO.File]::ReadAllText($outputPath) } else { '' }
  Assert-True ($textOn.Contains('Mode=Worker;On=True;Off=False')) '-On 传递开启参数'
  Assert-Equal $procOn.ExitCode 7 '-On 返回底层脚本退出码'

  # 2. -Off 等待脚本并返回脚本退出码
  if (Test-Path -LiteralPath $outputPath) { Remove-Item -LiteralPath $outputPath -Force }
  $procOff = Start-Process -FilePath $exePath -ArgumentList '-Off' -PassThru -Wait -WindowStyle Hidden
  $textOff = if (Test-Path -LiteralPath $outputPath) { [System.IO.File]::ReadAllText($outputPath) } else { '' }
  Assert-True ($textOff.Contains('Mode=Worker;On=False;Off=True')) '-Off 传递关闭参数'
  Assert-Equal $procOff.ExitCode 7 '-Off 返回底层脚本退出码'

  # 3. 无参数打开界面：传递 -ShowRequest，不传 -UiLaunchRequested（以管理员运行时由界面脚本降权重启）
  if (Test-Path -LiteralPath $outputPath) { Remove-Item -LiteralPath $outputPath -Force }
  $procUi = Start-Process -FilePath $exePath -PassThru -WindowStyle Hidden
  [void]$procUi.WaitForExit(5000)
  Assert-Equal $procUi.ExitCode 0 '无参数启动返回 0'
  Assert-True (Wait-OutputFile -Path $outputPath) '无参数启动触发同目录界面脚本'
  $textUi = if (Test-Path -LiteralPath $outputPath) { [System.IO.File]::ReadAllText($outputPath) } else { '' }
  Assert-True ($textUi.Contains('Mode=UI;ShowRequest=True;UiLaunchRequested=False')) '无参数启动传递界面参数且不跳过降权检查'

  # 4. 新协议 URI 作为界面请求处理
  foreach ($uri in @('powersavingplan://adjust')) {
    if (Test-Path -LiteralPath $outputPath) { Remove-Item -LiteralPath $outputPath -Force }
    $procUri = Start-Process -FilePath $exePath -ArgumentList ('"' + $uri + '"') -PassThru -WindowStyle Hidden
    [void]$procUri.WaitForExit(5000)
    Assert-Equal $procUri.ExitCode 0 ('协议 URI 返回 0：' + $uri)
    Assert-True (Wait-OutputFile -Path $outputPath) ('协议 URI 触发界面脚本：' + $uri)
    $textUri = if (Test-Path -LiteralPath $outputPath) { [System.IO.File]::ReadAllText($outputPath) } else { '' }
    Assert-True ($textUri.Contains('Mode=UI')) ('协议 URI 打开界面而非 CLI：' + $uri)
  }

  # 4b. URI 中夹带 -On / -Off 时仍只打开界面，不触发 CLI
  if (Test-Path -LiteralPath $outputPath) { Remove-Item -LiteralPath $outputPath -Force }
  $procInject = Start-Process -FilePath $exePath -ArgumentList '"powersavingplan://adjust" -Off' -PassThru -WindowStyle Hidden
  [void]$procInject.WaitForExit(5000)
  Assert-True (Wait-OutputFile -Path $outputPath) '协议 URI 夹带 -Off 时仍触发界面脚本'
  $textInject = if (Test-Path -LiteralPath $outputPath) { [System.IO.File]::ReadAllText($outputPath) } else { '' }
  Assert-True ($textInject.Contains('Mode=UI') -and -not $textInject.Contains('Mode=Worker')) '协议 URI 夹带 -Off 不会触发 CLI'

  # 5. 非法参数组合返回 2 且不启动脚本
  if (Test-Path -LiteralPath $outputPath) { Remove-Item -LiteralPath $outputPath -Force }
  $procBad = Start-Process -FilePath $exePath -ArgumentList '-Unknown' -PassThru -Wait -WindowStyle Hidden
  Assert-Equal $procBad.ExitCode 2 '未知参数返回 2'
  $procBoth = Start-Process -FilePath $exePath -ArgumentList '-On -Off' -PassThru -Wait -WindowStyle Hidden
  Assert-Equal $procBoth.ExitCode 2 '-On 与 -Off 同时使用返回 2'
  Assert-True (-not (Test-Path -LiteralPath $outputPath)) '非法参数不会启动任何脚本'

  # 6. 脚本缺失返回 3
  Rename-Item -LiteralPath $uiPath -NewName 'PowerControlUi.ps1.bak'
  try {
    $procMissing = Start-Process -FilePath $exePath -PassThru -Wait -WindowStyle Hidden
    Assert-Equal $procMissing.ExitCode 3 '界面脚本缺失返回 3'
  }
  finally {
    Rename-Item -LiteralPath (Join-Path $tempRoot 'PowerControlUi.ps1.bak') -NewName 'PowerControlUi.ps1'
  }

  # 7. 启动器源码包含新脚本名、版本与参数，且不含旧品牌痕迹
  $sourceText = [System.IO.File]::ReadAllText((Join-Path $projectRoot 'launcher\PowerSavingPlan.cs'), [System.Text.Encoding]::UTF8)
  Assert-True ($sourceText -notmatch '(?i)doubao|豆包') '启动器源码不含旧品牌痕迹'
  Assert-True ($sourceText.Contains('PowerSavingWorker.ps1') -and $sourceText.Contains('PowerControlUi.ps1')) '启动器调用新英文脚本'
  Assert-True ($sourceText.Contains('1.0.2.0') -and $sourceText.Contains('1.0.2')) '启动器声明 1.0.2.0 版本信息'
  Assert-True ($sourceText.Contains('-On') -and $sourceText.Contains('-Off')) '启动器实现显式 -On / -Off 参数'

  # 8. BuildLauncher.ps1 支持 -Version 注入自定义版本号（含预发布后缀）
  $customExePath = Join-Path $tempRoot 'PowerSavingPlan-CustomVer.exe'
  & (Join-Path $projectRoot 'build\BuildLauncher.ps1') -OutputPath $customExePath -Version '2.3.4-beta.1' | Out-Null
  Assert-True (Test-Path -LiteralPath $customExePath) '带 -Version 编译生成自定义版本启动器'
  $customVerInfo = (Get-Item -LiteralPath $customExePath).VersionInfo
  Assert-Equal $customVerInfo.FileVersion '2.3.4.0' '自定义版本 FileVersion 应为 4 段数字'
  Assert-Equal $customVerInfo.ProductVersion '2.3.4-beta.1' '自定义版本 ProductVersion 应保留完整版本字符串'
}
finally {
  Remove-Item Env:LAUNCHER_TEST_OUTPUT -ErrorAction SilentlyContinue
  if (Test-Path -LiteralPath $tempRoot) { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Output ('完成，共 ' + $script:testFailures.Count + ' 项失败。')
if ($script:testFailures.Count -gt 0) { exit 1 }