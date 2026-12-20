# BuildPackage.ps1
# 1. 编译 PowerSavingPlan.exe；
# 2. 按固定白名单将运行所需的脚本、图标和说明文档暂存到 build\stage\app；
# 3. 生成解压即用的便携压缩包 build\dist\portable\PowerSavingPlan-Portable-<版本>.zip；
# 4. 调用 Inno Setup 6 生成安装程序 build\dist\installer\PowerSavingPlan-Setup-<版本>.exe；
# 5. 生成 build\dist\SHA256SUMS.txt。

[CmdletBinding()]
param(
  [string]$Version = '1.0.2',
  [string]$IsccPath = '',
  [switch]$SkipStage
)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$buildRoot = $PSScriptRoot
$distRoot = Join-Path $buildRoot 'dist'
$stageRoot = Join-Path $buildRoot 'stage'
$stageDir = Join-Path $stageRoot 'app'
$portableOutputDir = Join-Path $distRoot 'portable'
$installerOutputDir = Join-Path $distRoot 'installer'
$portableTempRoot = Join-Path $stageRoot 'portable'
$portableFolderName = 'PowerSavingPlan-' + $Version
$portableStageDir = Join-Path $portableTempRoot $portableFolderName
$portableZipPath = Join-Path $portableOutputDir ('PowerSavingPlan-Portable-' + $Version + '.zip')
$installerPath = Join-Path $installerOutputDir ('PowerSavingPlan-Setup-' + $Version + '.exe')

if ($Version -notmatch '^(\d+)\.(\d+)\.(\d+)(?:\.(\d+))?(?:-[0-9A-Za-z.-]+)?$') {
  throw ('版本号格式无效：' + $Version)
}
$versionPart4 = if ([string]::IsNullOrEmpty($Matches[4])) { '0' } else { $Matches[4] }
$numericVersion = '{0}.{1}.{2}.{3}' -f $Matches[1], $Matches[2], $Matches[3], $versionPart4

$runtimeFiles = @(
  'PathConfig.ps1',
  'SettingsValidation.ps1',
  'ProcessMutex.ps1',
  'AtomicFileWrite.ps1',
  'Notifications.ps1',
  'SensorQuality.ps1',
  'ControlAlgorithm.ps1',
  'WindowLayout.ps1',
  'UiLauncher.ps1',
  'PowerSavingWorker.ps1',
  'PowerControlUi.ps1',
  'InstallMaintenance.ps1',
  'Install.ps1',
  'Repair.ps1',
  'Uninstall.ps1',
  'ImportLegacyData.ps1',
  'OpenPowerControl.vbs',
  'StartPowerTray.vbs',
  'PowerSavingIcon.ico',
  'PowerSavingIcon.png',
  'PowerTrayIcon.ico'
)
$documentationFiles = @(
  'README.md',
  'INSTALLATION.md',
  'LICENSE'
)
$expectedStagedNames = @('PowerSavingPlan.exe') + $runtimeFiles + $documentationFiles

if (-not $SkipStage) {
  if ([System.IO.Directory]::Exists($stageDir)) {
    Remove-Item -LiteralPath $stageDir -Recurse -Force
  }
  [void][System.IO.Directory]::CreateDirectory($stageDir)

  & (Join-Path $PSScriptRoot 'BuildLauncher.ps1') -OutputPath (Join-Path $stageDir 'PowerSavingPlan.exe') -Version $Version | Out-Null

  foreach ($name in ($runtimeFiles + $documentationFiles)) {
    $source = Join-Path $projectRoot $name
    if (-not [System.IO.File]::Exists($source)) { throw ('打包缺少文件：' + $name) }
    Copy-Item -LiteralPath $source -Destination (Join-Path $stageDir $name) -Force
  }
  $actualStagedNames = @(Get-ChildItem -LiteralPath $stageDir -File | Select-Object -ExpandProperty Name)
  $unexpectedStagedNames = @($actualStagedNames | Where-Object { $expectedStagedNames -notcontains $_ })
  $missingStagedNames = @($expectedStagedNames | Where-Object { $actualStagedNames -notcontains $_ })
  if ($unexpectedStagedNames.Count -gt 0 -or $missingStagedNames.Count -gt 0) {
    throw ('安装暂存目录文件清单不符合白名单。多余：' + ($unexpectedStagedNames -join '、') + '；缺少：' + ($missingStagedNames -join '、'))
  }
  $stagedSubDirs = @(Get-ChildItem -LiteralPath $stageDir -Directory -Recurse)
  if ($stagedSubDirs.Count -gt 0) {
    throw '安装暂存目录不允许包含子目录。'
  }
  Write-Output ('应用暂存目录已生成（白名单 ' + $actualStagedNames.Count + ' 个文件）：' + $stageDir)
}

$actualStageFiles = @(Get-ChildItem -LiteralPath $stageDir -File | Select-Object -ExpandProperty Name)
$stageUnexpected = @($actualStageFiles | Where-Object { $expectedStagedNames -notcontains $_ })
$stageMissing = @($expectedStagedNames | Where-Object { $actualStageFiles -notcontains $_ })
if ($stageUnexpected.Count -gt 0 -or $stageMissing.Count -gt 0) {
  throw ('暂存目录与白名单不一致，停止构建。多余：' + ($stageUnexpected -join '、') + '；缺少：' + ($stageMissing -join '、'))
}

# 便携压缩包：与安装包共用同一份纯净白名单文件，解压后双击 PowerSavingPlan.exe 即可使用。
if ([System.IO.Directory]::Exists($portableTempRoot)) {
  Remove-Item -LiteralPath $portableTempRoot -Recurse -Force
}
[void][System.IO.Directory]::CreateDirectory($portableStageDir)
foreach ($item in (Get-ChildItem -LiteralPath $stageDir -File)) {
  Copy-Item -LiteralPath $item.FullName -Destination (Join-Path $portableStageDir $item.Name) -Force
}
if (-not [System.IO.Directory]::Exists($portableOutputDir)) {
  [void][System.IO.Directory]::CreateDirectory($portableOutputDir)
}
if ([System.IO.File]::Exists($portableZipPath)) { Remove-Item -LiteralPath $portableZipPath -Force }
Add-Type -AssemblyName System.IO.Compression.FileSystem
[System.IO.Compression.ZipFile]::CreateFromDirectory(
  $portableStageDir,
  $portableZipPath,
  [System.IO.Compression.CompressionLevel]::Optimal,
  $true)
Remove-Item -LiteralPath $portableTempRoot -Recurse -Force -ErrorAction SilentlyContinue
if (-not [System.IO.File]::Exists($portableZipPath)) {
  throw ('未找到预期的便携压缩包输出：' + $portableZipPath)
}
$archive = [System.IO.Compression.ZipFile]::OpenRead($portableZipPath)
try {
  $zipEntries = @($archive.Entries | Where-Object { -not $_.FullName.EndsWith('/') } | ForEach-Object { $_.FullName.Replace('\', '/') })
  $expectedZipEntries = @($expectedStagedNames | ForEach-Object { $portableFolderName + '/' + $_ })
  $extraZip = @($zipEntries | Where-Object { $expectedZipEntries -notcontains $_ })
  $missingZip = @($expectedZipEntries | Where-Object { $zipEntries -notcontains $_ })
  if ($extraZip.Count -gt 0 -or $missingZip.Count -gt 0) {
    throw ('便携压缩包文件清单不符合白名单。多余：' + ($extraZip -join '、') + '；缺少：' + ($missingZip -join '、'))
  }
}
finally {
  $archive.Dispose()
}
Write-Output ('便携压缩包构建完成：' + $portableZipPath)

if (-not [System.IO.Directory]::Exists($installerOutputDir)) {
  [void][System.IO.Directory]::CreateDirectory($installerOutputDir)
}

if ([string]::IsNullOrWhiteSpace($IsccPath)) {
  $programFilesX86 = ''
  try { $programFilesX86 = [Environment]::GetFolderPath('ProgramFilesX86') } catch { $programFilesX86 = '' }
  $candidates = @()
  if (-not [string]::IsNullOrWhiteSpace($programFilesX86)) { $candidates += (Join-Path $programFilesX86 'Inno Setup 6\ISCC.exe') }
  if (-not [string]::IsNullOrWhiteSpace($env:ProgramFiles)) { $candidates += (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe') }
  if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) { $candidates += (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe') }
  foreach ($candidate in $candidates) {
    if (-not [string]::IsNullOrWhiteSpace($candidate) -and [System.IO.File]::Exists($candidate)) {
      $IsccPath = $candidate
      break
    }
  }
}
if ([string]::IsNullOrWhiteSpace($IsccPath) -or -not [System.IO.File]::Exists($IsccPath)) {
  throw '未找到 Inno Setup 6 的 ISCC.exe。请先安装 Inno Setup 6，或通过 -IsccPath 指定 ISCC.exe 路径。'
}

$issPath = Join-Path $PSScriptRoot 'PowerSavingPlan.iss'
$isccArguments = @(
  ('/DAppVersion=' + $Version),
  ('/DAppNumericVersion=' + $numericVersion),
  ('/DSourceDir=' + $stageDir),
  ('/DOutputDir=' + $installerOutputDir),
  $issPath
)
& $IsccPath @isccArguments
if ($LASTEXITCODE -ne 0) { throw ('Inno Setup 编译失败，ISCC 退出码：' + $LASTEXITCODE) }

if (-not [System.IO.File]::Exists($installerPath)) {
  throw ('未找到预期的安装包输出：' + $installerPath)
}
Write-Output ('安装包构建完成：' + $installerPath)

$hashLines = New-Object System.Collections.Generic.List[string]
foreach ($artifact in @($portableZipPath, $installerPath)) {
  $hash = (Get-FileHash -LiteralPath $artifact -Algorithm SHA256).Hash.ToLowerInvariant()
  $relative = $artifact.Substring($distRoot.Length).TrimStart('\').Replace('\', '/')
  [void]$hashLines.Add($hash + '  ' + $relative)
}
$sumsPath = Join-Path $distRoot 'SHA256SUMS.txt'
[System.IO.File]::WriteAllLines($sumsPath, $hashLines.ToArray(), (New-Object System.Text.UTF8Encoding($false)))
Write-Output ('校验值已生成：' + $sumsPath)
Get-Item -LiteralPath $portableZipPath, $installerPath | Select-Object FullName, Length