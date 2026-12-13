#Requires -Version 5.1

[CmdletBinding()]
param(
    [string]$Config="$PSScriptRoot/config.json",
    [switch]$Live,
    [string]$Approval,
    [ValidateSet("Diagnostics","Backup","Validate","Patch")]
    [string]$Mode="Diagnostics"
)

$ErrorActionPreference = 'Stop'

$modulePath = Join-Path $PSScriptRoot 'Modules'
$manifest = Join-Path $modulePath 'SqlServer\22.4.5.1\SqlServer.psd1'

if (!(Test-Path -LiteralPath $manifest)) {
    throw "Required SqlServer module not found: $manifest"
}

$env:PSModulePath = "$modulePath;$env:PSModulePath"

Write-Host "[SQLGuard] Loading dependencies..." -ForegroundColor Cyan

Import-Module $manifest -Force -ErrorAction Stop
Import-Module "$PSScriptRoot/SQLGuard.psm1" -Force

Write-Host "[SQLGuard] Dependencies loaded." -ForegroundColor Green

Invoke-SQLGuard -Config $Config -Live:$Live -Approval $Approval -Mode $Mode

