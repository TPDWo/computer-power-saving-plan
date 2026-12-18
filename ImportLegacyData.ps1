# ImportLegacyData.ps1
# 将旧便携目录中的稳定用户数据（功耗设置、联动设置、控制算法记忆和日志）复制到新的用户数据目录。
# 只导入目标位置尚不存在的文件，不覆盖新版本已有配置；不导入运行状态、事务、请求标记或通知队列。

[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$LegacyRoot,
  [string]$DataRoot = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PathConfig.ps1')
. (Join-Path $PSScriptRoot 'AtomicFileWrite.ps1')
. (Join-Path $PSScriptRoot 'SettingsValidation.ps1')
. (Join-Path $PSScriptRoot 'LinkageMode.ps1')

$legacy = Resolve-PowerSavingPlanPath -Path $LegacyRoot -Label '旧版数据目录'
if (-not [System.IO.Directory]::Exists($legacy)) {
  throw ('旧版数据目录不存在：' + $legacy)
}
$paths = Get-PowerSavingPlanPaths -ProgramRoot $PSScriptRoot -DataRoot $DataRoot
if ([string]::Equals($legacy, $paths.DataRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
  throw '旧版数据目录与新数据目录相同，无需导入。'
}

function Import-LegacyDataFile {
  param(
    [Parameter(Mandatory = $true)][string]$Name,
    [Parameter(Mandatory = $true)][string]$SourcePath,
    [Parameter(Mandatory = $true)][string]$DestinationPath,
    [scriptblock]$Validator = $null
  )
  if (-not [System.IO.File]::Exists($SourcePath)) {
    return [pscustomobject]@{ Name = $Name; Action = 'Missing'; DestinationPath = $DestinationPath; Reason = '源文件不存在' }
  }
  if ([System.IO.File]::Exists($DestinationPath)) {
    return [pscustomobject]@{ Name = $Name; Action = 'SkippedExisting'; DestinationPath = $DestinationPath; Reason = '目标文件已存在，未覆盖' }
  }
  if ($null -ne $Validator) {
    $reason = ''
    try {
      $validatorResult = & $Validator $SourcePath
      if ($validatorResult -is [string]) {
        if (-not [string]::IsNullOrWhiteSpace($validatorResult)) { $reason = $validatorResult }
      }
      elseif ($null -eq $validatorResult -or -not [bool]$validatorResult) {
        $reason = '旧文件内容校验未通过'
      }
    }
    catch {
      $reason = '旧文件内容校验失败：' + $_.Exception.Message
    }
    if (-not [string]::IsNullOrWhiteSpace($reason)) {
      return [pscustomobject]@{ Name = $Name; Action = 'SkippedInvalid'; DestinationPath = $DestinationPath; Reason = $reason }
    }
  }
  Ensure-PowerSavingPlanParentDirectory -FilePath $DestinationPath -Label '用户数据目录'
  $tempPath = $DestinationPath + '.import.' + [guid]::NewGuid().ToString('N') + '.tmp'
  try {
    [System.IO.File]::Copy($SourcePath, $tempPath, $false)
    if ([System.IO.File]::Exists($DestinationPath)) {
      return [pscustomobject]@{ Name = $Name; Action = 'SkippedExisting'; DestinationPath = $DestinationPath; Reason = '目标文件已存在，未覆盖' }
    }
    [System.IO.File]::Move($tempPath, $DestinationPath)
    return [pscustomobject]@{ Name = $Name; Action = 'Imported'; DestinationPath = $DestinationPath; Reason = '' }
  }
  finally {
    try { if ([System.IO.File]::Exists($tempPath)) { [System.IO.File]::Delete($tempPath) } } catch { }
  }
}

$results = New-Object System.Collections.Generic.List[object]

$powerValidator = {
  param([string]$Path)
  $parsed = Read-PowerSettingsFile -Path $Path
  if (-not $parsed.Success) { return ('功耗设置无效：' + [string]$parsed.ErrorMessage) }
  return ''
}
$linkageValidator = {
  param([string]$Path)
  $parsed = Read-LinkageSettingsFile -Path $Path
  if (-not $parsed.FileExists) { return '联动设置文件不存在' }
  if (-not $parsed.Success) { return ('联动设置无效：' + [string]$parsed.ErrorMessage) }
  return ''
}
$jsonValidator = {
  param([string]$Path)
  try {
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop
    $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
    if ($null -eq $parsed) { return 'JSON 内容为空' }
    return ''
  }
  catch {
    return ('JSON 校验失败：' + $_.Exception.Message)
  }
}

[void]$results.Add((Import-LegacyDataFile -Name '功耗设置.json' -SourcePath (Join-Path $legacy '功耗设置.json') -DestinationPath $paths.SettingsPath -Validator $powerValidator))
[void]$results.Add((Import-LegacyDataFile -Name '联动设置.json' -SourcePath (Join-Path $legacy '联动设置.json') -DestinationPath $paths.LinkageSettingsPath -Validator $linkageValidator))
[void]$results.Add((Import-LegacyDataFile -Name '控制算法记忆.json' -SourcePath (Join-Path $legacy '控制算法记忆.json') -DestinationPath $paths.ControlMemoryPath -Validator $jsonValidator))

$legacyLogDir = Join-Path $legacy '日志'
$logMappings = @(
  [pscustomobject]@{ Source = '省电日志.txt'; Destination = $paths.LogPath },
  [pscustomobject]@{ Source = '省电日志_旧.txt'; Destination = $paths.OldLogPath },
  [pscustomobject]@{ Source = '采样记录.csv'; Destination = (Join-Path $paths.LogDir 'sensor-samples.csv') },
  [pscustomobject]@{ Source = '采样记录_旧.csv'; Destination = (Join-Path $paths.LogDir 'sensor-samples.old.csv') }
)
foreach ($mapping in $logMappings) {
  $sourceLog = Join-Path $legacyLogDir $mapping.Source
  [void]$results.Add((Import-LegacyDataFile -Name ('日志\' + $mapping.Source) -SourcePath $sourceLog -DestinationPath $mapping.Destination))
}

$summary = [pscustomobject]@{
  LegacyRoot = $legacy
  DataRoot = $paths.DataRoot
  Results = $results.ToArray()
  ImportedCount = @($results | Where-Object { $_.Action -eq 'Imported' }).Count
  SkippedExistingCount = @($results | Where-Object { $_.Action -eq 'SkippedExisting' }).Count
  SkippedInvalidCount = @($results | Where-Object { $_.Action -eq 'SkippedInvalid' }).Count
}

Write-Output ('旧版数据目录：' + $summary.LegacyRoot)
Write-Output ('新用户数据目录：' + $summary.DataRoot)
foreach ($item in $summary.Results) {
  if ($item.Action -eq 'Imported') { Write-Output ('已导入：' + $item.Name + ' -> ' + $item.DestinationPath) }
  elseif ($item.Action -eq 'SkippedExisting') { Write-Output ('已跳过（目标已存在）：' + $item.Name) }
  elseif ($item.Action -eq 'SkippedInvalid') { Write-Output ('已跳过（内容无效）：' + $item.Name + '：' + $item.Reason) }
}
Write-Output ('导入完成：导入 ' + $summary.ImportedCount + ' 项，目标已存在跳过 ' + $summary.SkippedExistingCount + ' 项，无效跳过 ' + $summary.SkippedInvalidCount + ' 项。未导入运行状态、事务、请求标记或通知队列。')
return $summary