# RunAllTests.ps1
# 依次在 Windows PowerShell 5.1 中运行全部自动化测试；每个测试使用独立进程和临时数据目录。

[CmdletBinding()]
param(
  [string]$PowerShellPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
)

$ErrorActionPreference = 'Stop'
if (-not [System.IO.File]::Exists($PowerShellPath)) { throw ('找不到 Windows PowerShell：' + $PowerShellPath) }

$tests = @(
  'TestControlAlgorithm.ps1',
  'TestSensorQuality.ps1',
  'TestLinkageMode.ps1',
  'TestLinkageWorkflow.ps1',
  'TestConfigRevisionAck.ps1',
  'TestNotificationQueue.ps1',
  'TestWindowLayout.ps1',
  'TestInputValidation.ps1',
  'TestFileLogFaultTolerance.ps1',
  'TestSingleInstance.ps1',
  'TestRecoveryTransaction.ps1',
  'TestPollingOverhead.ps1',
  'TestUiLauncher.ps1',
  'TestTrayMenu.ps1',
  'TestWorkerStopRequest.ps1',
  'TestTrayHostHealth.ps1',
  'TestInstallMaintenance.ps1',
  'TestPathSeparationAndMigration.ps1',
  'TestFullReviewRegression.ps1',
  'TestStatusProbe.ps1',
  'TestLauncher.ps1'
)

$failed = New-Object System.Collections.Generic.List[string]
foreach ($test in $tests) {
  $path = Join-Path $PSScriptRoot $test
  Write-Output ('===== 运行测试：' + $test + ' =====')
  & $PowerShellPath -NoProfile -ExecutionPolicy Bypass -File $path
  if ($LASTEXITCODE -ne 0) {
    [void]$failed.Add($test + '（退出码 ' + $LASTEXITCODE + '）')
  }
}

Write-Output ('测试汇总：共 ' + $tests.Count + ' 个，失败 ' + $failed.Count + ' 个。')
if ($failed.Count -gt 0) {
  foreach ($item in $failed) { Write-Output ('失败：' + $item) }
  exit 1
}
Write-Output '全部自动化测试通过。'