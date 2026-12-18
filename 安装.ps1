[CmdletBinding()]
param(
  [switch]$DesktopShortcut
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '安装维护.ps1')

$result = Invoke-PowerSavingIntegration -Mode 'Install' -ProjectRoot $PSScriptRoot -DesktopShortcut:$DesktopShortcut
Write-PowerSavingIntegrationSummary -Result $result
