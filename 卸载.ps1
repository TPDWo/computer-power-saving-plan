[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '安装维护.ps1')

$result = Invoke-PowerSavingUninstall -ProjectRoot $PSScriptRoot
Write-PowerSavingIntegrationSummary -Result $result
