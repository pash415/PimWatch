#Requires -Version 7.0
<#
.SYNOPSIS
  Installs (or updates) the PimWatch module for the current user, plus its dependency Az.Accounts.
.EXAMPLE
  ./install.ps1
  ./install.ps1 -WithExtras   # also installs BurntToast (toasts) and ConsoleGuiTools (picker)
#>
param([switch]$WithExtras)
$ErrorActionPreference = 'Stop'

$src  = Join-Path $PSScriptRoot 'module/PimWatch'
$dest = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PowerShell/Modules/PimWatch'

if (-not (Get-Module Az.Accounts -ListAvailable)) {
    Write-Host 'Installing Az.Accounts…' -ForegroundColor Cyan
    Install-Module Az.Accounts -Scope CurrentUser -Force
}
if ($WithExtras) {
    Install-Module BurntToast, Microsoft.PowerShell.ConsoleGuiTools -Scope CurrentUser -Force
}

New-Item -ItemType Directory -Path $dest -Force | Out-Null
Copy-Item -Path (Join-Path $src '*') -Destination $dest -Recurse -Force
Get-ChildItem $dest -Recurse -File | Unblock-File

$cfgDir = Join-Path $HOME '.pimwatch'
$cfg    = Join-Path $cfgDir 'config.json'
if (-not (Test-Path $cfg)) {
    New-Item -ItemType Directory -Path $cfgDir -Force | Out-Null
    Copy-Item (Join-Path $src 'config.sample.json') $cfg
    Write-Host "Created $cfg. Edit the bundles to match your roles." -ForegroundColor Yellow
}

Import-Module PimWatch -Force
$v = (Get-Module PimWatch).Version
Write-Host "PimWatch $v installed to $dest" -ForegroundColor Green
Write-Host 'Next: Connect-Pim -TenantId <customer> -SkipGraph, then pim' -ForegroundColor Green
