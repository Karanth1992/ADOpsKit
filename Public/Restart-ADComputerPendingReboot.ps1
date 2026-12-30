function Restart-ADComputerPendingReboot {
<#
.SYNOPSIS
    Safely performs rolling restarts of computers that have a pending reboot,
    waiting for each host to return before moving to the next.

.DESCRIPTION
    Companion to Install-ADComputerUpdate and Get-ADUpdateComplianceReport for
    out-of-band remediation. Accepts either an Active Directory OU (-SearchBase)
    or an explicit list of computer names (-ComputerName).

    All remote communication uses explicit DCOM CIM sessions (RPC TCP 135 +
    dynamic RPC) and TCP port probes - no WinRM/PSRemoting is used or required.

    For each target computer, one at a time:
      1. Probes TCP port 135 (Test-ADOKTcpPort). Offline hosts are recorded as
         Offline and skipped.
      2. Checks OS pending-reboot indicators (Test-ADOKPendingReboot via
         StdRegProv: CBS RebootPending, Windows Update RebootRequired, and
         PendingFileRenameOperations).
      3. Checks SCCM root/ccm/ClientSDK:CCM_SoftwareUpdate for EvaluationState
         8, 9, or 10 (isolated so non-SCCM hosts work normally).
      4. Skips hosts with no pending reboot (Status = NoRebootPending).
      5. For hosts pending reboot (gated by ShouldProcess / -WhatIf):
         - Records initial Win32_OperatingSystem.LastBootUpTime.
         - Calls Win32_OperatingSystem.Reboot over DCOM.
         - Polls until the host returns AND LastBootUpTime advances (so it
           cannot falsely declare recovery before shutdown finishes).
         - Optionally verifies critical services via Win32_Service over DCOM.

    By default, if a restarted computer fails to come back online within
    -MaxWaitMinutes (or a verified service is not Running), the rolling loop
    HALTS immediately so remaining servers/DCs stay online. Specify
    -ContinueOnFailure to override this safeguard.

.PARAMETER SearchBase
    Distinguished name of the Active Directory OU containing target computers,
    for example 'OU=AppServers,DC=contoso,DC=com'.

.PARAMETER ComputerName
    One or more computer names or FQDNs to check and reboot if pending.

.PARAMETER IncludeDisabled
    Include disabled AD computer accounts when using -SearchBase.

.PARAMETER VerifyService
    Optional list of Windows service names (for example 'CcmExec', 'W32Time',
    or 'NTDS','Netlogon','DNS' for DCs) to verify as Running after reboot.

.PARAMETER MaxWaitMinutes
    Maximum minutes to wait for each restarted host to return with a newer
    LastBootUpTime. Default is 10.

.PARAMETER PollIntervalSeconds
    Seconds between recovery polls while waiting for a restarted host.
    Default is 15.

.PARAMETER TimeoutSeconds
    TCP port 135 pre-flight timeout in seconds per computer. Default is 3.

.PARAMETER ContinueOnFailure
    Continue processing remaining hosts even if a restart fails, times out, or
    a verified service is not Running. Default is to halt on first failure.

.PARAMETER OutputFolder
    Folder where the CSV restart log is written.
    Defaults to C:\Temp\Reports\Restart-ADComputerPendingReboot.

.PARAMETER Credential
    Optional credential for DCOM CIM sessions to remote computers.

.EXAMPLE
    Restart-ADComputerPendingReboot -SearchBase 'OU=AppServers,DC=contoso,DC=com' -WhatIf
    Shows which servers in the OU have a pending reboot without restarting any.

.EXAMPLE
    Restart-ADComputerPendingReboot -ComputerName 'APP01.contoso.com','APP02.contoso.com' -VerifyService 'W32Time','CcmExec' -Confirm:$false
    Reboots only the listed servers that have a pending reboot, one at a time,
    verifying W32Time and CcmExec are Running after each returns.

.OUTPUTS
    [PSCustomObject] with ComputerName, Status, PendingSource, RebootAction,
    BootTimeBefore, BootTimeAfter, RecoverySeconds, ServiceStatus, Details, Timestamp.
    Status is Unknown when the pending-reboot check could not run; the host is
    not restarted.

.NOTES
    Author:   K Shankar R Karanth
    Website:  https://karanth.ovh
    Version:  1.0
    Type:     Mutating (restarts computers that report a pending reboot).
              Supports -WhatIf / -Confirm.
    AD Tier:  Tier 0 when restarting Domain Controllers / identity servers;
              Tier 1 when restarting member servers; Tier 2 for workstations.
    Requires: ActiveDirectory RSAT module when using -SearchBase (loaded at
              runtime), and local Administrator / DCOM shutdown rights on
              target computers. WinRM/PSRemoting is not used.
    CLM Note: Uses Test-ADOKTcpPort (System.Net.Sockets.TcpClient), which requires
              FullLanguage or WDAC/AppLocker allow-listing under CLM.
    Runs on Windows PowerShell 5.1 and PowerShell 7.x (Windows).
#>

    [CmdletBinding(DefaultParameterSetName = 'ByOU', SupportsShouldProcess = $true, ConfirmImpact = 'High')]
    param(
        [Parameter(ParameterSetName = 'ByOU')]
        [string]$SearchBase,

        [Parameter(ParameterSetName = 'ByName', Mandatory = $true, ValueFromPipeline = $true)]
        [ValidateNotNullOrEmpty()]
        [string[]]$ComputerName,

        [Parameter(ParameterSetName = 'ByOU')]
        [switch]$IncludeDisabled,

        [string[]]$VerifyService = @(),

        [ValidateRange(1, 120)]
        [int]$MaxWaitMinutes = 10,

        [ValidateRange(5, 120)]
        [int]$PollIntervalSeconds = 15,

        [ValidateRange(1, 60)]
        [int]$TimeoutSeconds = 3,

        [switch]$ContinueOnFailure,

        [string]$OutputFolder = 'C:\Temp\Reports\Restart-ADComputerPendingReboot',

        [System.Management.Automation.PSCredential]$Credential
    )

    begin {
        Set-StrictMode -Version Latest
        $collectedTargets = [System.Collections.Generic.List[string]]::new()
        $results          = [System.Collections.Generic.List[PSCustomObject]]::new()
    }

    process {
        if ($PSCmdlet.ParameterSetName -eq 'ByName') {
            foreach ($name in $ComputerName) {
                if (-not [string]::IsNullOrWhiteSpace($name)) {
                    $collectedTargets.Add($name.Trim())
                }
            }
        }
    }

    end {
        $null = Start-ADOKLog -FunctionName 'Restart-ADComputerPendingReboot' -BoundParameters $PSBoundParameters -IsWhatIf ([bool]$WhatIfPreference)
        try {
        # ============ TARGET DISCOVERY ============

        if ($PSCmdlet.ParameterSetName -eq 'ByOU') {
            if ([string]::IsNullOrWhiteSpace($SearchBase)) {
                $SearchBase = (Read-Host 'Enter target OU distinguished name (e.g. OU=AppServers,DC=contoso,DC=com)').Trim()
            }
            if ([string]::IsNullOrWhiteSpace($SearchBase)) {
                throw 'SearchBase (target OU distinguished name) is required when -ComputerName is not specified.'
            }

            Import-Module ActiveDirectory -ErrorAction Stop
            Write-ADOKStep "Enumerating computers in OU '$SearchBase'..."
            $adFilter = if ($IncludeDisabled) { '*' } else { 'Enabled -eq $true' }
            $adComputers = @(Get-ADComputer -SearchBase $SearchBase -Filter $adFilter -Properties DNSHostName, Enabled -ErrorAction Stop |
                Sort-Object Name)

            if ($adComputers.Count -eq 0) {
                Write-ADOKLog -Level ERROR -Message "No computers were found in OU '$SearchBase'. No restarts were performed."
                Write-Error "No computers were found in OU '$SearchBase'. No restarts were performed."
                return
            }

            foreach ($c in $adComputers) {
                $target = if (-not [string]::IsNullOrWhiteSpace($c.DNSHostName)) { [string]$c.DNSHostName } else { [string]$c.Name }
                $collectedTargets.Add($target)
            }
        }

        $targets = @($collectedTargets | Select-Object -Unique)
        if ($targets.Count -eq 0) {
            Write-ADOKLog -Level ERROR -Message 'No target computers were provided. No restarts were performed.'
            Write-Error 'No target computers were provided. No restarts were performed.'
            return
        }

        Write-ADOKOk "Checking $($targets.Count) computer(s) for pending reboot (rolling, one at a time)..."

        # ============ MAIN ROLLING LOOP ============

        $halted = $false
        $cleanVerifyServices = @($VerifyService | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() })

        foreach ($targetName in $targets) {
            $nowText = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            Write-ADOKStep "Checking $targetName..."

            $record = [ordered]@{
                ComputerName    = $targetName
                Status          = 'Unknown'
                PendingSource   = 'None'
                RebootAction    = 'None'
                BootTimeBefore  = $null
                BootTimeAfter   = $null
                RecoverySeconds = $null
                ServiceStatus   = ''
                Details         = ''
                Timestamp       = $nowText
            }

            if (-not (Test-ADOKTcpPort -ComputerName $targetName -Port 135 -TimeoutSeconds $TimeoutSeconds)) {
                $record.Status  = 'Offline'
                $record.Details = "TCP port 135 (RPC/DCOM) unreachable within ${TimeoutSeconds}s."
                Write-ADOKWarn "$targetName : Offline"
                $results.Add([PSCustomObject]$record)
                continue
            }

            $cimSession = $null
            $pendingSources = [System.Collections.Generic.List[string]]::new()
            $preBootTime = $null
            $osInstance  = $null

            try {
                # Explicit DCOM CIM session (no WinRM/WSMan).
                $cimSession = New-ADOKDcomCimSession -ComputerName $targetName -Credential $Credential

                # 1. OS pending-reboot registry check (StdRegProv)
                $osPending = $false
                $osCheckError = $null
                try {
                    $osPending = Test-ADOKPendingReboot -CimSession $cimSession
                    if ($osPending) { $pendingSources.Add('OSRegistry') }
                }
                catch {
                    $osCheckError = $_.Exception.Message
                    Write-ADOKWarning "OS pending reboot check failed on $targetName : $osCheckError"
                }

                # 2. SCCM pending-reboot state check (isolated so non-SCCM hosts work normally)
                try {
                    $sccmPending = @(Get-CimInstance -CimSession $cimSession -Namespace 'root/ccm/ClientSDK' `
                        -ClassName 'CCM_SoftwareUpdate' -ErrorAction Stop |
                        Where-Object { [int]$_.EvaluationState -in 8, 9, 10 })
                    if ($sccmPending.Count -gt 0) {
                        $pendingSources.Add("SCCM($($sccmPending.Count))")
                    }
                }
                catch {
                    Write-Verbose "SCCM client check skipped/unavailable on $targetName : $($_.Exception.Message)"
                }

                if ($pendingSources.Count -eq 0 -and $osCheckError) {
                    $record.Status        = 'Unknown'
                    $record.PendingSource = 'Unknown'
                    $record.Details       = "Could not check for a pending reboot; skipped. $osCheckError"
                    $results.Add([PSCustomObject]$record)
                    continue
                }

                if ($pendingSources.Count -eq 0) {
                    $record.Status        = 'NoRebootPending'
                    $record.PendingSource = 'None'
                    $record.Details       = 'No pending reboot detected; skipped.'
                    Write-ADOKOk "$targetName : No reboot pending"
                    $results.Add([PSCustomObject]$record)
                    continue
                }

                $record.PendingSource = ($pendingSources -join '; ')

                # Read baseline OS instance and LastBootUpTime (real [datetime] from CIM).
                $osInstance            = Get-CimInstance -CimSession $cimSession -ClassName 'Win32_OperatingSystem' -ErrorAction Stop
                $preBootTime           = $osInstance.LastBootUpTime
                $record.BootTimeBefore = if ($preBootTime) { $preBootTime.ToString('yyyy-MM-dd HH:mm:ss') } else { '' }

                if (-not $PSCmdlet.ShouldProcess($targetName, "Reboot computer (pending source: $($record.PendingSource))")) {
                    $record.Status       = 'WhatIf'
                    $record.RebootAction = 'WhatIf'
                    $record.Details      = "Skipped under -WhatIf/-Confirm. Pending reboot source: $($record.PendingSource)."
                    $results.Add([PSCustomObject]$record)
                    continue
                }

                $rebootResult = Invoke-CimMethod -InputObject $osInstance -MethodName 'Reboot' -ErrorAction Stop
                if ($rebootResult.ReturnValue -ne 0) {
                    $record.Status       = 'RebootFailed'
                    $record.RebootAction = "Failed($($rebootResult.ReturnValue))"
                    $record.Details      = "Win32_OperatingSystem.Reboot returned ReturnValue=$($rebootResult.ReturnValue)."
                    Write-ADOKWarn "$targetName : Reboot call returned $($rebootResult.ReturnValue)"
                    $results.Add([PSCustomObject]$record)
                    if (-not $ContinueOnFailure) {
                        Write-ADOKWarning "Halting rolling reboot after failure on '$targetName'. Pass -ContinueOnFailure to proceed past failures."
                        $halted = $true
                        break
                    }
                    continue
                }

                $record.RebootAction = 'RebootInitiated'
                Write-ADOKStep "$targetName : Reboot initiated. Waiting up to $MaxWaitMinutes min for new boot..."
            }
            catch {
                $record.Status  = 'Error'
                $record.Details = $_.Exception.Message
                Write-ADOKWarn "$targetName : Error - $($_.Exception.Message)"
                $results.Add([PSCustomObject]$record)
                if (-not $ContinueOnFailure) {
                    Write-ADOKWarning "Halting rolling reboot after error on '$targetName'. Pass -ContinueOnFailure to proceed past failures."
                    $halted = $true
                    break
                }
                continue
            }
            finally {
                if ($cimSession) { Remove-CimSession -CimSession $cimSession -WhatIf:$false -Confirm:$false }
                $cimSession = $null
            }

            # ============ WAIT FOR RECOVERY (NEW BOOT TIME) ============

            $rebootStartedAt = Get-Date
            $deadline        = $rebootStartedAt.AddMinutes($MaxWaitMinutes)
            $recovered       = $false

            while ((Get-Date) -lt $deadline) {
                Start-Sleep -Seconds $PollIntervalSeconds
                if (-not (Test-ADOKTcpPort -ComputerName $targetName -Port 135 -TimeoutSeconds $TimeoutSeconds)) {
                    continue
                }

                $pollSession = $null
                try {
                    $pollSession = New-ADOKDcomCimSession -ComputerName $targetName -Credential $Credential
                    $newOs = Get-CimInstance -CimSession $pollSession -ClassName 'Win32_OperatingSystem' -ErrorAction Stop
                    $newBootTime = $newOs.LastBootUpTime

                    if ($null -eq $preBootTime -or ($null -ne $newBootTime -and $newBootTime -gt $preBootTime)) {
                        $recovered              = $true
                        $record.BootTimeAfter   = if ($newBootTime) { $newBootTime.ToString('yyyy-MM-dd HH:mm:ss') } else { '' }
                        $record.RecoverySeconds = [int]((Get-Date) - $rebootStartedAt).TotalSeconds

                        # Optional post-boot service verification over the same DCOM session.
                        if ($cleanVerifyServices.Count -gt 0) {
                            $serviceIssues = [System.Collections.Generic.List[string]]::new()
                            $serviceStates = [System.Collections.Generic.List[string]]::new()

                            foreach ($svcName in $cleanVerifyServices) {
                                $safeSvc = $svcName -replace "'", "''"
                                $svc = @(Get-CimInstance -CimSession $pollSession -ClassName 'Win32_Service' `
                                    -Filter "Name='$safeSvc'" -ErrorAction SilentlyContinue)
                                if ($svc.Count -eq 0) {
                                    $serviceStates.Add("${svcName}=NotFound")
                                    $serviceIssues.Add("$svcName not found")
                                }
                                else {
                                    $state = [string]$svc[0].State
                                    $serviceStates.Add("${svcName}=$state")
                                    if ($state -ne 'Running') {
                                        $serviceIssues.Add("$svcName is $state")
                                    }
                                }
                            }

                            $record.ServiceStatus = ($serviceStates -join '; ')
                            if ($serviceIssues.Count -gt 0) {
                                $record.Status  = 'RecoveredWithServiceIssues'
                                $record.Details = "Rebooted in $($record.RecoverySeconds)s, but service check failed: $($serviceIssues -join ', ')."
                                Write-ADOKWarn "$targetName : Recovered with service issues ($($record.ServiceStatus))"
                            }
                            else {
                                $record.Status  = 'RebootedOK'
                                $record.Details = "Rebooted and recovered in $($record.RecoverySeconds)s; all verified services Running."
                                Write-ADOKOk "$targetName : Rebooted and verified in $($record.RecoverySeconds)s"
                            }
                        }
                        else {
                            $record.Status  = 'RebootedOK'
                            $record.Details = "Rebooted and recovered in $($record.RecoverySeconds)s."
                            Write-ADOKOk "$targetName : Rebooted and recovered in $($record.RecoverySeconds)s"
                        }
                        break
                    }
                }
                catch {
                    Write-Verbose "Recovery poll still waiting on $targetName : $($_.Exception.Message)"
                }
                finally {
                    if ($pollSession) { Remove-CimSession -CimSession $pollSession -WhatIf:$false -Confirm:$false }
                }
            }

            if (-not $recovered) {
                $record.Status  = 'RecoveryTimeout'
                $record.Details = "Did not return with a newer LastBootUpTime within $MaxWaitMinutes minute(s)."
                Write-ADOKWarn "$targetName : Timed out waiting for recovery after $MaxWaitMinutes min"
            }

            $results.Add([PSCustomObject]$record)

            if ($record.Status -in @('RecoveryTimeout', 'RecoveredWithServiceIssues') -and -not $ContinueOnFailure) {
                Write-ADOKWarning "Halting rolling reboot after '$($record.Status)' on '$targetName'. Pass -ContinueOnFailure to proceed past failures."
                $halted = $true
                break
            }
        }

        # ============ EXPORT ============

        if (-not [string]::IsNullOrWhiteSpace($OutputFolder)) {
            $exportPath = Join-Path $OutputFolder ("$(Get-Date -Format 'yyyy-MM-dd_HHmmss')_PendingReboot.csv")
            if ($PSCmdlet.ShouldProcess($exportPath, 'Write rolling reboot CSV log')) {
                if (-not (Test-Path -LiteralPath $OutputFolder)) {
                    New-Item -ItemType Directory -Path $OutputFolder -Force | Out-Null
                }
                # -NoTypeInformation only on 5.1; PowerShell 7 never writes type info and 7.7+ warns it is obsolete.
                $csvTypeInfo = if ($PSVersionTable.PSVersion.Major -lt 6) { @{ NoTypeInformation = $true } } else { @{} }
                try {
                    $results | Export-Csv -LiteralPath $exportPath @csvTypeInfo -ErrorAction Stop
                    Write-ADOKOk "Restart log exported to: $exportPath"
                }
                catch {
                    Write-ADOKLog -Level ERROR -Message "Failed to export restart log to '$exportPath': $($_.Exception.Message)"
                    Write-Error "Failed to export restart log to '$exportPath': $($_.Exception.Message)"
                }
            }
        }

        # ============ SUMMARY ============

        $rebootedOkCount = @($results | Where-Object { $_.Status -eq 'RebootedOK' }).Count
        $skippedCount    = @($results | Where-Object { $_.Status -eq 'NoRebootPending' }).Count
        $issueCount      = @($results | Where-Object { $_.Status -in @('Error', 'RebootFailed', 'RecoveryTimeout', 'RecoveredWithServiceIssues', 'Offline', 'Unknown') }).Count

        Write-Host "`n===== ROLLING REBOOT SUMMARY =====" -ForegroundColor Cyan
        Write-Host "  Total Processed      : $($results.Count) of $($targets.Count)$(if ($halted) { ' (HALTED EARLY)' })"
        Write-Host "  Rebooted OK          : $rebootedOkCount" -ForegroundColor Green
        Write-Host "  No Reboot Pending    : $skippedCount" -ForegroundColor Green
        Write-Host "  Issues / Offline     : $issueCount" -ForegroundColor $(if ($issueCount -gt 0) { 'Yellow' } else { 'Green' })

        return $results
        }
        catch { Write-ADOKLog -Level ERROR -Message "$_"; throw }
        finally { Stop-ADOKLog }
    }
}
