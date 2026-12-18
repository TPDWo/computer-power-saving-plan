[CmdletBinding()]
param(
  [switch]$DesktopShortcut,
  [string]$DataRoot = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'InstallMaintenance.ps1')

$result = Invoke-PowerSavingIntegration -Mode 'Install' -ProjectRoot $PSScriptRoot -DesktopShortcut:$DesktopShortcut -DataRoot $DataRoot
Write-PowerSavingIntegrationSummary -Result $result