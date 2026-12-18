[CmdletBinding()]
param(
  [switch]$DesktopShortcut,
  [string]$DataRoot = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'InstallMaintenance.ps1')

$result = Invoke-PowerSavingIntegration -Mode 'Repair' -ProjectRoot $PSScriptRoot -DesktopShortcut:$DesktopShortcut -DataRoot $DataRoot
Write-PowerSavingIntegrationSummary -Result $result