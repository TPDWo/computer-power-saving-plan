# BuildLauncher.ps1
# 使用 Windows 自带的 .NET Framework C# 编译器生成 PowerSavingPlan.exe。
# 启动器只负责定位同目录 PowerShell 脚本并转发 -On / -Off 或打开界面，不承载业务逻辑。

[CmdletBinding()]
param(
  [string]$OutputPath = '',
  [string]$Version = ''
)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$sourcePath = Join-Path $projectRoot 'launcher\PowerSavingPlan.cs'
$iconPath = Join-Path $projectRoot 'PowerSavingIcon.ico'
if ([string]::IsNullOrWhiteSpace($OutputPath)) {
  $OutputPath = Join-Path $PSScriptRoot 'stage\app\PowerSavingPlan.exe'
}
$OutputPath = [System.IO.Path]::GetFullPath($OutputPath)
$outputDir = Split-Path -Parent $OutputPath
if (-not [string]::IsNullOrWhiteSpace($outputDir) -and -not [System.IO.Directory]::Exists($outputDir)) {
  [void][System.IO.Directory]::CreateDirectory($outputDir)
}
if (-not [System.IO.File]::Exists($sourcePath)) { throw ('找不到启动器源码：' + $sourcePath) }
if (-not [System.IO.File]::Exists($iconPath)) { throw ('找不到应用图标：' + $iconPath) }

$cscCandidates = @(
  (Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'),
  (Join-Path $env:SystemRoot 'Microsoft.NET\Framework\v4.0.30319\csc.exe')
)
$csc = $null
foreach ($candidate in $cscCandidates) {
  if ([System.IO.File]::Exists($candidate)) { $csc = $candidate; break }
}
if ($null -eq $csc) { throw '找不到 .NET Framework 4 的 csc.exe，无法构建启动器。' }

if ([System.IO.File]::Exists($OutputPath)) {
  Remove-Item -LiteralPath $OutputPath -Force
}

$tempVersionFile = $null
try {
  $compilerArguments = New-Object 'System.Collections.Generic.List[string]'
  foreach ($arg in @(
    '/nologo',
    '/target:winexe',
    '/optimize+',
    '/codepage:65001',
    ('/win32icon:' + $iconPath),
    ('/out:' + $OutputPath)
  )) {
    [void]$compilerArguments.Add($arg)
  }

  if (-not [string]::IsNullOrWhiteSpace($Version)) {
    if ($Version -notmatch '^(\d+)\.(\d+)\.(\d+)(?:\.(\d+))?(?:-[0-9A-Za-z.-]+)?$') {
      throw ('启动器版本号格式无效：' + $Version)
    }
    $part4 = if ([string]::IsNullOrEmpty($Matches[4])) { '0' } else { $Matches[4] }
    $numericVersion = '{0}.{1}.{2}.{3}' -f $Matches[1], $Matches[2], $Matches[3], $part4
    $escapedInfoVersion = $Version.Replace('\', '\\').Replace('"', '\"')
    $tempVersionFile = Join-Path ([System.IO.Path]::GetTempPath()) ('PowerSavingPlan-Version-' + [guid]::NewGuid().ToString('N') + '.cs')
    $versionSource = @(
      'using System.Reflection;',
      ("[assembly: AssemblyVersion(`"$numericVersion`")]"),
      ("[assembly: AssemblyFileVersion(`"$numericVersion`")]"),
      ("[assembly: AssemblyInformationalVersion(`"$escapedInfoVersion`")]")
    ) -join "`r`n"
    [System.IO.File]::WriteAllText($tempVersionFile, $versionSource, (New-Object System.Text.UTF8Encoding($false)))
    [void]$compilerArguments.Add('/define:CUSTOM_VERSION')
    [void]$compilerArguments.Add($tempVersionFile)
  }

  [void]$compilerArguments.Add($sourcePath)
  & $csc @($compilerArguments.ToArray())
  if ($LASTEXITCODE -ne 0) { throw ('启动器编译失败，csc 退出码：' + $LASTEXITCODE) }
}
finally {
  if ($null -ne $tempVersionFile -and [System.IO.File]::Exists($tempVersionFile)) {
    Remove-Item -LiteralPath $tempVersionFile -Force -ErrorAction SilentlyContinue
  }
}

if (-not [System.IO.File]::Exists($OutputPath)) { throw ('启动器编译后未找到输出文件：' + $OutputPath) }
Write-Output ('启动器构建完成：' + $OutputPath)
Get-Item -LiteralPath $OutputPath | Select-Object FullName, Length