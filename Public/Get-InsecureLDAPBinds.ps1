function Get-InsecureLDAPBinds {
<#
.SYNOPSIS
    Detects insecure LDAP binds across all domain controllers.

.DESCRIPTION
    Queries Event ID 2889 from the Directory Service log on every
    domain controller in the domain. Reports unsigned and simple LDAP
    binds which are a security risk and should be remediated before
    enforcing LDAP signing via Group Policy.

    Performs ping and RPC port 135 connectivity checks before querying
    each DC to avoid hanging on unreachable hosts.

    Output is saved as a dated CSV to the OutputFolder parameter path.

.PARAMETER Hours
    How many hours back to search for events. Defaults to 24.

.PARAMETER OutputPath
    Folder where the CSV output file is written.
    Defaults to C:\ADOpsKit\Reports\Get-InsecureLDAPBinds

.EXAMPLE
    Get-InsecureLDAPBinds
    Checks the last 24 hours across all DCs.

.EXAMPLE
    Get-InsecureLDAPBinds -Hours 72
    Checks the last 72 hours across all DCs.

.EXAMPLE
    Get-InsecureLDAPBinds -Hours 48 -OutputFolder "C:\Reports\LDAP"
    Checks the last 48 hours and writes the CSV to a custom folder.

.NOTES
    Author:   K Shankar R Karanth
    Website:  https://karanth.ovh
    Version:  1.1
    Run as Domain Admin or equivalent with WMI/DCOM access to all DCs
    (RPC TCP 135 + dynamic RPC). WinRM is not used.
    Runs on Windows PowerShell 5.1 and PowerShell 7.x (Windows).

    Version 1.1 changes (2026-11-28, tested on 5.1 and 7.7):
    - Get-WmiObject replaced with CIM over an explicit DCOM session
      (Get-ADOKCimInstance). TimeGenerated is now compared as [datetime]
      directly; the ManagementDateTimeConverter step only worked with the
      WMI string form.
#>

    [CmdletBinding()]
    Param (
        [Parameter(Mandatory = $false, Position = 0)]
        [Int]$Hours = 24,

        [string]$OutputPath = 'C:\ADOpsKit\Reports\Get-InsecureLDAPBinds'
    )

    Set-StrictMode -Version Latest
    $null = Start-ADOKLog -FunctionName 'Get-InsecureLDAPBinds' -BoundParameters $PSBoundParameters
    try {
    $dateString = Get-Date -Format "yyyy-MM-dd"
    $since      = (Get-Date).AddHours(-$Hours)

    if (-not (Test-Path -LiteralPath $OutputPath)) {
        New-Item -ItemType Directory -Path $OutputPath | Out-Null
    }

    $DomainControllers    = Get-ADDomainController -Filter *
    $AllInsecureLDAPBinds = [System.Collections.Generic.List[PSCustomObject]]::new()

    # Track coverage so "none found" is never reported for DCs that were not checked.
    $queriedCount = 0
    $gaps         = [System.Collections.Generic.List[string]]::new()

    foreach ($DC in $DomainControllers) {
        $ComputerName = $DC.HostName
        Write-Host "Checking connectivity to $ComputerName..."

        if (-not (Test-Connection -ComputerName $ComputerName -Count 1 -Quiet -ErrorAction SilentlyContinue)) {
            Write-ADOKWarning "$ComputerName is not responding to ping. Skipping."
            $gaps.Add("$ComputerName (no ping)")
            continue
        }

        if (-not (Test-ADOKTcpPort -ComputerName $ComputerName -Port 135 -TimeoutSeconds 15)) {
            Write-ADOKWarning "Cannot connect to RPC port 135 on $ComputerName. Skipping."
            $gaps.Add("$ComputerName (RPC unreachable)")
            continue
        }

        Write-Host "Connectivity OK for $ComputerName. Querying event logs via WMI..."

        $level = Get-ADOKLdapDiagnosticLevel -ComputerName $ComputerName
        if ($null -eq $level) {
            Write-ADOKWarning "Could not read the LDAP diagnostic level on $ComputerName, so event 2889 logging is unconfirmed."
            $gaps.Add("$ComputerName (diagnostic level unknown)")
        }
        elseif ($level -lt 2) {
            Write-ADOKWarning "$ComputerName does not log insecure binds: '16 LDAP Interface Events' is $level, needs 2."
            $gaps.Add("$ComputerName (2889 logging off)")
        }

        try {
            $wmiQuery = "SELECT * FROM Win32_NTLogEvent WHERE Logfile='Directory Service' AND EventCode=2889"
            # CIM over DCOM (no WinRM); works on 5.1 and PowerShell 7.
            $Events   = @(Get-ADOKCimInstance -ComputerName $ComputerName -Query $wmiQuery)

            # CIM returns TimeGenerated as [datetime]; no DMTF conversion needed.
            $FilteredEvents = @($Events | Where-Object { $_.TimeGenerated -ge $since })
        }
        catch {
            Write-ADOKWarning "WMI query failed for $ComputerName : $_"
            $gaps.Add("$ComputerName (event query failed)")
            continue
        }

        $queriedCount++

        foreach ($LdapEvent in $FilteredEvents) {
          try {
            if (-not $LdapEvent.InsertionStrings -or $LdapEvent.InsertionStrings.Count -lt 3) {
                Write-ADOKWarning "Event on $ComputerName has fewer than 3 InsertionStrings (unexpected format) - skipping."
                continue
            }

            $Client      = $LdapEvent.InsertionStrings[0]
            $User        = $LdapEvent.InsertionStrings[1]
            $BindTypeRaw = $LdapEvent.InsertionStrings[2]

            $IPAddress = $null
            $Port      = $null

            if ($Client) {
                # Client can be "ip:port" (IPv4) or "[ipv6]:port" (IPv6, bracketed).
                # Anchor on the trailing ':<port>' rather than a blind LastIndexOf,
                # which mis-splits IPv6 addresses that contain multiple colons.
                if ($Client -match '^\[(?<addr>[0-9A-Fa-f:]+)\]:(?<port>\d+)$') {
                    $IPAddress = $Matches.addr
                    $Port      = $Matches.port
                }
                elseif ($Client -match '^(?<addr>[^:]+):(?<port>\d+)$') {
                    $IPAddress = $Matches.addr
                    $Port      = $Matches.port
                }
                else {
                    # No recognizable trailing port (e.g. bare IPv6 with no port) - keep the raw value.
                    $IPAddress = $Client
                }
            }

            $BindType = switch ($BindTypeRaw) {
                "0"     { "Unsigned" }
                "1"     { "Simple"   }
                default { "Unknown"  }
            }

            $ClientName = $null
            if ($IPAddress) {
                try {
                    $ClientName = ([System.Net.Dns]::GetHostEntry($IPAddress)).HostName
                }
                catch {
                    $ClientName = $null
                }
            }

            $AllInsecureLDAPBinds.Add([PSCustomObject]@{
                DCName     = $ComputerName
                ClientName = $ClientName
                IPAddress  = $IPAddress
                Port       = $Port
                User       = $User
                BindType   = $BindType
            })
          }
          catch {
            Write-ADOKWarning "Failed to process an insecure LDAP bind event on $ComputerName : $($_.Exception.Message)"
          }
        }

        Write-Host "Events collected from $ComputerName."
    }

    $outputFile = Join-Path $OutputPath "${dateString}_InsecureLDAPBinds.csv"

    if ($AllInsecureLDAPBinds.Count -gt 0) {
        # -NoTypeInformation only on 5.1; PowerShell 7.7+ warns it is obsolete.
        $csvTypeInfo = if ($PSVersionTable.PSVersion.Major -lt 6) { @{ NoTypeInformation = $true } } else { @{} }
        $AllInsecureLDAPBinds | Export-Csv @csvTypeInfo -LiteralPath $outputFile
        Write-ADOKLog -Message "$($AllInsecureLDAPBinds.Count) record(s) saved to $outputFile"
        Write-Host "$($AllInsecureLDAPBinds.Count) record(s) saved to $outputFile"
    }
    elseif ($queriedCount -gt 0 -and $gaps.Count -eq 0) {
        Write-ADOKLog -Message "No insecure LDAP binds found in the last $Hours hours on $queriedCount DC(s)."
        Write-Host "No insecure LDAP binds found in the last $Hours hours."
    }

    if ($queriedCount -eq 0) {
        Write-ADOKLog -Level ERROR -Message "No domain controller could be queried. Result is UNKNOWN. $($gaps -join ', ')"
        Write-Error "No domain controller could be queried. Result is UNKNOWN. $($gaps -join ', ')"
    }
    elseif ($gaps.Count -gt 0) {
        Write-ADOKWarning "Results are incomplete: $($gaps -join ', ')"
    }
    }
    catch { Write-ADOKLog -Level ERROR -Message "$_"; throw }
    finally { Stop-ADOKLog }
}
