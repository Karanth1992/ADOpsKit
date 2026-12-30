#Requires -Version 5.1
<#
.SYNOPSIS
    Copies this ADOpsKit checkout to one or more management servers.

.DESCRIPTION
    Copies only the module files (manifest, loader, Public, Private, en-US) into
    <Modules root>\ADOpsKit\<version> and verifies every file by SHA256, so
    Import-Module ADOpsKit works on the target. For remote servers the copy goes
    over the SMB admin share (\\server\C$). WinRM is not used.

    Makes changes: creates or (with -Force) replaces that version folder. The
    new copy is staged and verified first, so a failed copy leaves the old
    version in place. Other versions are not touched.

.PARAMETER ComputerName
    Management server name(s). Requires admin rights and TCP 445 to each.

.PARAMETER ModulesPath
    A Modules folder to install into instead of a remote server, for example
    'C:\Program Files\WindowsPowerShell\Modules' when run on the server itself.

.PARAMETER Force
    Replace this version if it is already installed.

.EXAMPLE
    .\Tools\Install-ADOpsKitToServer.ps1 -ComputerName MGMT01 -WhatIf

.EXAMPLE
    .\Tools\Install-ADOpsKitToServer.ps1 -ComputerName MGMT01 -Force

.OUTPUTS
    One object per target: Target, Version, Path, Status, Detail.

.NOTES
    Author : K Shankar R Karanth
    Tier   : Tier 0 when the target is the server that manages domain controllers.
    Needs  : Windows PowerShell 5.1 or PowerShell 7 (Windows). Not signed: hosts
             enforcing AllSigned or WDAC need the module signed first.
#>
[CmdletBinding(SupportsShouldProcess = $true, DefaultParameterSetName = 'Computer')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'Computer')]
    [ValidateNotNullOrEmpty()]
    [string[]]$ComputerName,

    [Parameter(Mandatory = $true, ParameterSetName = 'Path')]
    [ValidateNotNullOrEmpty()]
    [string]$ModulesPath,

    [switch]$Force
)

Set-StrictMode -Version Latest

$source  = Split-Path -Path $PSScriptRoot -Parent
$version = (Import-PowerShellDataFile -LiteralPath (Join-Path $source 'ADOpsKit.psd1')).ModuleVersion
$items   = 'ADOpsKit.psd1', 'ADOpsKit.psm1', 'Public', 'Private', 'en-US'

$targets = if ($PSCmdlet.ParameterSetName -eq 'Computer') {
    foreach ($computer in $ComputerName) {
        [pscustomobject]@{ Target = $computer; Root = "\\$computer\C`$\Program Files\WindowsPowerShell\Modules" }
    }
}
else {
    [pscustomobject]@{ Target = $env:COMPUTERNAME; Root = $ModulesPath }
}

foreach ($target in @($targets)) {
    $destination = Join-Path (Join-Path $target.Root 'ADOpsKit') $version
    $staging     = "$destination.staging"
    $result      = [pscustomobject]@{ Target = $target.Target; Version = $version; Path = $destination; Status = 'Failed'; Detail = '' }

    try {
        if (-not (Test-Path -LiteralPath $target.Root)) {
            throw "Cannot reach '$($target.Root)'. Check the server name, admin rights and TCP 445."
        }
        if ((Test-Path -LiteralPath $destination) -and -not $Force) {
            $result.Status = 'Skipped'
            $result.Detail = 'This version is already installed. Use -Force to replace it.'
        }
        elseif (-not $PSCmdlet.ShouldProcess($destination, "Install ADOpsKit $version")) {
            $result.Status = 'WhatIf'
        }
        else {
            if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction Stop }
            New-Item -ItemType Directory -Path $staging -Force -ErrorAction Stop | Out-Null
            foreach ($item in $items) {
                Copy-Item -LiteralPath (Join-Path $source $item) -Destination $staging -Recurse -Force -ErrorAction Stop
            }

            $files = @(foreach ($item in $items) { Get-ChildItem -LiteralPath (Join-Path $source $item) -Recurse -File })
            foreach ($file in $files) {
                $relative = $file.FullName.Substring($source.Length + 1)
                $copy     = Join-Path $staging $relative
                if ((Get-FileHash -LiteralPath $file.FullName).Hash -ne (Get-FileHash -LiteralPath $copy -ErrorAction Stop).Hash) {
                    throw "Hash mismatch after copying '$relative'."
                }
            }

            if (Test-Path -LiteralPath $destination) { Remove-Item -LiteralPath $destination -Recurse -Force -ErrorAction Stop }
            Move-Item -LiteralPath $staging -Destination $destination -ErrorAction Stop
            $result.Status = 'Installed'
            $result.Detail = "$($files.Count) files verified."
        }
    }
    catch {
        $result.Detail = $_.Exception.Message
        Write-Warning "$($target.Target): $($result.Detail)"
    }

    $result
}
