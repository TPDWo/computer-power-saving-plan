[CmdletBinding()]
param(
  [switch]$DesktopShortcut
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '安装维护.ps1')

$result = Invoke-PowerSavingIntegration -Mode 'Repair' -ProjectRoot $PSScriptRoot -DesktopShortcut:$DesktopShortcut
Write-PowerSavingIntegrationSummary -Result $result
