[CmdletBinding()]
param(
  [string]$DataRoot = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'InstallMaintenance.ps1')

$result = Invoke-PowerSavingUninstall -ProjectRoot $PSScriptRoot -DataRoot $DataRoot
Write-PowerSavingIntegrationSummary -Result $result