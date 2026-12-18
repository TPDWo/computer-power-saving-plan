[CmdletBinding()]
param(
  [switch]$DesktopShortcut,
  [switch]$SkipProjectShortcut,
  [string]$DataRoot = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'InstallMaintenance.ps1')

$result = Invoke-PowerSavingIntegration -Mode 'Install' -ProjectRoot $PSScriptRoot -DesktopShortcut:$DesktopShortcut -SkipProjectShortcut:$SkipProjectShortcut -DataRoot $DataRoot
Write-PowerSavingIntegrationSummary -Result $result