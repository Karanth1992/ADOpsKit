function Test-DCPortHealth {
<#
.SYNOPSIS
    Tests critical port availability across all Active Directory
    domain controllers and outputs a colour-coded summary report.

.DESCRIPTION
    Checks all domain controllers in the current domain against
    a predefined list of ports required for AD health - including
    Kerberos, LDAP, DNS, RPC, SMB, and Global Catalog.

    Uses async TCP connections with a configurable timeout so
    unreachable hosts do not cause the script to hang.

    Outputs results to the console as a colour-coded table and
    optionally exports to CSV. Status is Open, Closed, or NotTested (UDP ports).

.PARAMETER TimeoutSeconds
    TCP connection timeout per port in seconds. Default is 3.

.PARAMETER ExportPath
    Optional path to export results as CSV.
    Example: "C:\temp\DCPortHealth.csv"

.EXAMPLE
    Test-DCPortHealth
    Checks all DCs with default 3 second timeout.

.EXAMPLE
    Test-DCPortHealth -TimeoutSeconds 5 -ExportPath "C:\temp\DCPortHealth.csv"
    Checks all DCs with 5 second timeout and exports to CSV.

.NOTES
    Author:   K Shankar R Karanth
    Website:  https://karanth.ovh
    Version:  1.1
    Run as Domain Admin or equivalent with network access to DCs.
    Runs on Windows PowerShell 5.1 and PowerShell 7.x (Windows).

    Version 1.1 changes (2026-11-28, tested on 5.1 and 7.7):
    - If DC discovery returns nothing, the function now writes an error and
      stops instead of printing "All ports open on all domain controllers".
    - "Full results exported" is only printed when Export-Csv succeeded;
      a failed export is now an error.
    - -NoTypeInformation is only passed on 5.1 (7.7+ warns it is obsolete).

    137 (NetBIOS-NS) and 138 (NetBIOS-DGM) are UDP ports. This function
    tests TCP only, so their rows show NotTested.

    Port reference:
    88    - Kerberos
    53    - DNS
    135   - RPC Endpoint Mapper
    137   - NetBIOS Name Service
    138   - NetBIOS Datagram
    139   - NetBIOS Session
    389   - LDAP
    445   - SMB
    464   - Kerberos Password Change
    636   - LDAPS
    3268  - Global Catalog LDAP
    3269  - Global Catalog LDAPS
    3389  - RDP
#>

    [CmdletBinding()]
    param (
        [int]$TimeoutSeconds = 3,
        [string]$ExportPath  = "C:\ADOpsKit\Reports\Test-DCPortHealth\$(Get-Date -Format 'yyyy-MM-dd')_DCPortHealth.csv"
    )

    Set-StrictMode -Version Latest
    $null = Start-ADOKLog -FunctionName 'Test-DCPortHealth' -BoundParameters $PSBoundParameters
    try {

    # ============ PORT DEFINITIONS ============

    $portsToCheck = [ordered]@{
        88   = 'Kerberos'
        53   = 'DNS'
        135  = 'RPC'
        137  = 'NetBIOS-NS'
        138  = 'NetBIOS-DGM'
        139  = 'NetBIOS-SSN'
        389  = 'LDAP'
        445  = 'SMB'
        464  = 'Kerberos-PW'
        636  = 'LDAPS'
        3268 = 'GC-LDAP'
        3269 = 'GC-LDAPS'
        3389 = 'RDP'
    }

    # ============ MAIN ============

    # Fail instead of reporting "All ports open" when nothing was tested.
    $domainControllers = @(Get-ADDomainController -Filter * -ErrorAction Stop)
    if ($domainControllers.Count -eq 0) {
        Write-ADOKLog -Level ERROR -Message "No domain controllers were returned by Get-ADDomainController, so no ports were tested."
        Write-Error "No domain controllers were returned by Get-ADDomainController, so no ports were tested."
        return
    }
    $results = [System.Collections.Generic.List[PSCustomObject]]::new()

    foreach ($dc in $domainControllers) {
        Write-Host "`nChecking $($dc.HostName) [$($dc.Site)]..." -ForegroundColor Cyan

        foreach ($entry in $portsToCheck.GetEnumerator()) {
            $port        = $entry.Key
            $serviceName = $entry.Value
            if ($port -in 137, 138) {
                # UDP-only ports: a TCP probe would always report them Closed.
                $status = 'NotTested'
                $color  = 'Gray'
            }
            else {
                $isOpen = Test-ADOKTcpPort -ComputerName $dc.HostName -Port $port -TimeoutSeconds $TimeoutSeconds
                $status = if ($isOpen) { 'Open' } else { 'Closed' }
                $color  = if ($isOpen) { 'Green' } else { 'Red' }
                if (-not $isOpen) { Write-ADOKLog -Level WARN -Message "$($dc.HostName) port $port ($serviceName) Closed" }
            }

            Write-Host "  Port $($port.ToString().PadRight(5)) $($serviceName.PadRight(14)) $status" -ForegroundColor $color

            $results.Add([PSCustomObject]@{
                DomainController = $dc.HostName
                Site             = $dc.Site
                Port             = $port
                Service          = $serviceName
                Status           = $status
            })
        }
    }

    # ============ SUMMARY ============

    # @() guards against the common case (no closed ports): a pipeline that
    # produces zero output objects collapses to $null when assigned, not an
    # empty array, which would make the .Count check below throw under
    # StrictMode - and silently misbehave without it.
    $closed = @($results | Where-Object { $_.Status -eq 'Closed' })

    Write-Host "`n===== CLOSED PORTS SUMMARY =====" -ForegroundColor Yellow

    if ($closed.Count -eq 0) {
        Write-Host "All tested ports open on all domain controllers." -ForegroundColor Green
    }
    else {
        $closed | Sort-Object DomainController, Port |
            Format-Table DomainController, Site, Port, Service, Status -AutoSize
    }

    # ============ EXPORT ============

    if ($ExportPath -ne "") {
        $exportDir = Split-Path -LiteralPath $ExportPath
        if ($exportDir -and -not (Test-Path -LiteralPath $exportDir)) { New-Item -ItemType Directory -Path $exportDir -Force | Out-Null }
        # -NoTypeInformation only on 5.1; PowerShell 7.7+ warns it is obsolete.
        $csvTypeInfo = if ($PSVersionTable.PSVersion.Major -lt 6) { @{ NoTypeInformation = $true } } else { @{} }
        try {
            $results | Sort-Object DomainController, Port |
                Export-Csv -LiteralPath $ExportPath @csvTypeInfo -ErrorAction Stop
            Write-Host "Full results exported to $ExportPath" -ForegroundColor Green
        }
        catch {
            Write-ADOKLog -Level ERROR -Message "Failed to export results to '$ExportPath': $($_.Exception.Message)"
            Write-Error "Failed to export results to '$ExportPath': $($_.Exception.Message)"
        }
    }
    }
    catch { Write-ADOKLog -Level ERROR -Message "$_"; throw }
    finally { Stop-ADOKLog }
}
