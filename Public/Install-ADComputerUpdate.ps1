function Install-ADComputerUpdate {
<#
.SYNOPSIS
    Triggers SCCM/ConfigMgr installation of a specific KB update across computers
    in an Active Directory OU (for out-of-band remediation).

.DESCRIPTION
    Enumerates computer objects in the specified OU using the ActiveDirectory module
    and connects to each reachable computer over an explicit DCOM CIM session
    (RPC TCP 135 + dynamic RPC) - no WinRM/PSRemoting is used or required.

    For each computer, the function:
      1. Performs a fast TCP 135 reachability probe (Test-ADOKTcpPort).
      2. Checks whether the KB is already installed via Win32_QuickFixEngineering.
      3. Queries root/ccm/ClientSDK:CCM_SoftwareUpdate for the target ArticleID.
      4. If the update is missing and available in Software Center, invokes
         CCM_SoftwareUpdatesManager.InstallUpdates with the matching update instance.
      5. Checks pending-reboot registry indicators (StdRegProv) and SCCM
         EvaluationState (8, 9, 10).

    By default, this function NEVER automatically reboots target computers; it
    reports PendingReboot clearly so operators control restart timing. Specify
    -AllowReboot to trigger Win32_OperatingSystem.Reboot ONLY on targets that
    already report a pending reboot after installation check/trigger.

    Note on reboot control: CCM_SoftwareUpdatesManager.InstallUpdates in
    root/ccm/ClientSDK accepts only CCMUpdates and respects your SCCM deployment
    and maintenance window settings. This function does not pass undocumented
    arguments and does not suppress SCCM server-side policy.

    All actions per computer are isolated in try/catch so one offline or failed
    host does not stop remediation for the rest of the OU. Writes a timestamped
    CSV log under C:\Temp\Reports\Install-ADComputerUpdate\ by default and
    returns structured result objects.

.PARAMETER SearchBase
    Distinguished name of the Active Directory OU containing target computers,
    for example 'OU=Servers,DC=contoso,DC=com'. Prompts interactively if omitted.

.PARAMETER KBId
    Knowledge Base identifier to install, with or without the 'KB' prefix
    (for example 'KB5050009' or '5050009'). Prompts interactively if omitted.

.PARAMETER IncludeDisabled
    Include disabled AD computer accounts when enumerating the target OU.

.PARAMETER AllowReboot
    If specified, calls Win32_OperatingSystem.Reboot over DCOM on computers that
    report PendingReboot = $true (gated by ShouldProcess / -WhatIf).
    Defaults to $false (never auto-reboot). No reboot is sent while an install
    is running (RebootAction = 'Deferred (install in progress)').
    It does not wait between computers, so every host already pending a reboot
    restarts at about the same time. Do not use it on domain controllers; use
    Restart-ADComputerPendingReboot, which restarts one at a time.

.PARAMETER TimeoutSeconds
    TCP port 135 pre-flight timeout in seconds per computer. Default is 3.

.PARAMETER OutputFolder
    Folder where the CSV remediation log is written.
    Defaults to C:\Temp\Reports\Install-ADComputerUpdate.

.PARAMETER Credential
    Optional credential for DCOM CIM sessions to remote computers.

.EXAMPLE
    Install-ADComputerUpdate -SearchBase 'OU=AppServers,DC=contoso,DC=com' -KBId 'KB5050009' -WhatIf
    Shows which servers in the OU would receive KB5050009 via SCCM without making changes.

.EXAMPLE
    Install-ADComputerUpdate -SearchBase 'OU=AppServers,DC=contoso,DC=com' -KBId '5050009' -Confirm:$false
    Triggers SCCM installation of KB5050009 on all missing servers in the OU without rebooting.

.EXAMPLE
    Install-ADComputerUpdate -SearchBase 'OU=AppServers,DC=contoso,DC=com' -KBId 'KB5050009' -AllowReboot
    Triggers installation and reboots targets that report a pending reboot (with confirmation).

.OUTPUTS
    [PSCustomObject] with ComputerName, KBId, Status, SccmEvaluationState,
    AlreadyInstalled, PendingReboot, RebootAction, ReturnValue, Details, Timestamp.

.NOTES
    Author:   K Shankar R Karanth
    Website:  https://karanth.ovh
    Version:  1.0
    Type:     Mutating (triggers SCCM update installation; optional reboot with -AllowReboot).
              Supports -WhatIf / -Confirm.
    AD Tier:  Tier 0 when targeting Domain Controllers / identity servers;
              Tier 1 when targeting member servers; Tier 2 for workstations.
    Requires: ActiveDirectory RSAT module (loaded at runtime), SCCM/ConfigMgr client
              on target endpoints, and local Administrator / delegated DCOM rights
              on targets. WinRM/PSRemoting is not used.
    CLM Note: Uses standard CIM cmdlets and Test-ADOKTcpPort (System.Net.Sockets.TcpClient,
              which requires FullLanguage or WDAC/AppLocker allow-listing under CLM).
    Runs on Windows PowerShell 5.1 and PowerShell 7.x (Windows).
#>

    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
    param(
        [string]$SearchBase,

        [string]$KBId,

        [switch]$IncludeDisabled,

        [switch]$AllowReboot,

        [ValidateRange(1, 60)]
        [int]$TimeoutSeconds = 3,

        [string]$OutputFolder = 'C:\Temp\Reports\Install-ADComputerUpdate',

        [System.Management.Automation.PSCredential]$Credential
    )

    Set-StrictMode -Version Latest
    $null = Start-ADOKLog -FunctionName 'Install-ADComputerUpdate' -BoundParameters $PSBoundParameters -IsWhatIf ([bool]$WhatIfPreference)
    try {

    # ============ CONFIGURATION & INPUT NORMALIZATION ============

    if ([string]::IsNullOrWhiteSpace($SearchBase)) {
        $SearchBase = (Read-Host 'Enter target OU distinguished name (e.g. OU=Servers,DC=contoso,DC=com)').Trim()
    }
    if ([string]::IsNullOrWhiteSpace($SearchBase)) {
        throw 'SearchBase (target OU distinguished name) is required.'
    }

    if ([string]::IsNullOrWhiteSpace($KBId)) {
        $KBId = (Read-Host 'Enter KB Article ID (e.g. KB5050009 or 5050009)').Trim()
    }
    if ($KBId -notmatch '^(?i)(?:KB)?(\d{5,8})$') {
        throw "Invalid KBId '$KBId'. Expected format like 'KB5050009' or '5050009'."
    }
    $kbNumeric = $Matches[1]
    $kbNormal  = "KB$kbNumeric"

    # ============ DISCOVER TARGET COMPUTERS ============

    Import-Module ActiveDirectory -ErrorAction Stop

    Write-ADOKStep "Enumerating computers in OU '$SearchBase'..."
    $adFilter = if ($IncludeDisabled) { '*' } else { 'Enabled -eq $true' }
    $computers = @(Get-ADComputer -SearchBase $SearchBase -Filter $adFilter -Properties DNSHostName, Enabled -ErrorAction Stop |
        Sort-Object Name)

    if ($computers.Count -eq 0) {
        Write-ADOKLog -Level ERROR -Message "No computers were found in OU '$SearchBase'. No update actions were performed."
        Write-Error "No computers were found in OU '$SearchBase'. No update actions were performed."
        return
    }

    Write-ADOKOk "Found $($computers.Count) computer(s). Target update: $kbNormal"

    # ============ MAIN ============

    $results = [System.Collections.Generic.List[PSCustomObject]]::new()
    $nowText = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')

    foreach ($computer in $computers) {
        $targetName = if (-not [string]::IsNullOrWhiteSpace($computer.DNSHostName)) {
            [string]$computer.DNSHostName
        }
        else {
            [string]$computer.Name
        }

        Write-ADOKStep "Processing $targetName ($kbNormal)..."

        $record = [ordered]@{
            ComputerName        = $targetName
            KBId                = $kbNormal
            Status              = 'Unknown'
            SccmEvaluationState = 'NotQueried'
            AlreadyInstalled    = $false
            PendingReboot       = 'Unknown'
            RebootAction        = 'None'
            ReturnValue         = $null
            Details             = ''
            Timestamp           = $nowText
        }

        if (-not (Test-ADOKTcpPort -ComputerName $targetName -Port 135 -TimeoutSeconds $TimeoutSeconds)) {
            $record.Status  = 'Offline'
            $record.Details = "TCP port 135 (RPC/DCOM) unreachable within ${TimeoutSeconds}s."
            Write-ADOKWarn "$targetName : Offline (TCP 135 unreachable)"
            $results.Add([PSCustomObject]$record)
            continue
        }

        $cimSession = $null
        try {
            # Explicit DCOM CIM session (no WinRM/WSMan).
            $cimSession = New-ADOKDcomCimSession -ComputerName $targetName -Credential $Credential

            # Check OS pending reboot state first (isolated so registry issues don't abort install).
            $osPendingReboot = $false
            try {
                $osPendingReboot = Test-ADOKPendingReboot -CimSession $cimSession
                $record.PendingReboot = [string]$osPendingReboot
            }
            catch {
                $record.PendingReboot = 'Unknown'
                Write-Verbose "Pending reboot check failed on $targetName : $($_.Exception.Message)"
            }

            # Check if KB is already present via Win32_QuickFixEngineering.
            $qfeMatches = @()
            try {
                $qfeMatches = @(Get-CimInstance -CimSession $cimSession -ClassName 'Win32_QuickFixEngineering' `
                    -Filter "HotFixID='$kbNormal'" -ErrorAction Stop)
            }
            catch {
                Write-Verbose "Win32_QuickFixEngineering query failed on $targetName : $($_.Exception.Message)"
            }

            # Query SCCM client SDK for matching update.
            $sccmUpdates = @()
            $sccmError   = $null
            try {
                $sccmUpdates = @(Get-CimInstance -CimSession $cimSession -Namespace 'root/ccm/ClientSDK' `
                    -ClassName 'CCM_SoftwareUpdate' -Filter "ArticleID='$kbNumeric'" -ErrorAction Stop)
            }
            catch {
                $sccmError = $_.Exception.Message
                if ($qfeMatches.Count -eq 0) {
                    $record.SccmEvaluationState = 'ClientUnavailable'
                    throw "The SCCM client could not be queried, so $kbNormal cannot be installed from here: $sccmError"
                }
            }

            $targetUpdate = $null
            if ($sccmUpdates.Count -gt 0) {
                $targetUpdate = $sccmUpdates[0]
                $stateCode    = [int]$targetUpdate.EvaluationState
                $record.SccmEvaluationState = Get-ADOKSccmEvalStateName -StateCode $stateCode
                if ($stateCode -in 8, 9, 10) {
                    $osPendingReboot = $true
                    $record.PendingReboot = 'True'
                }
            }
            else {
                $record.SccmEvaluationState = if ($sccmError) { 'ClientUnavailable' } else { 'NotFound' }
            }

            $sccmInstalled = ($null -ne $targetUpdate -and [int]$targetUpdate.ComplianceState -eq 1)
            if ($qfeMatches.Count -gt 0 -or $sccmInstalled) {
                $record.AlreadyInstalled = $true
                if ($osPendingReboot) {
                    $record.Status  = 'AlreadyInstalledPendingReboot'
                    $record.Details = "$kbNormal is already installed, but the computer has a pending reboot."
                }
                else {
                    $record.Status  = 'AlreadyInstalled'
                    $record.Details = "$kbNormal is already installed."
                }
                Write-ADOKOk "$targetName : $($record.Status)"
            }
            elseif ($null -eq $targetUpdate) {
                $record.Status  = 'NotAvailableInSCCM'
                $record.Details = "ArticleID $kbNumeric was not found in root/ccm/ClientSDK:CCM_SoftwareUpdate. Verify deployment/collection targeting and Machine Policy / Software Update Scan cycle."
                Write-ADOKWarn "$targetName : Not available in SCCM Software Center"
            }
            elseif ([int]$targetUpdate.EvaluationState -in 2, 3, 4, 5, 6, 7, 11) {
                $record.Status  = 'AlreadyInProgress'
                $record.Details = "SCCM reports update state '$($record.SccmEvaluationState)'; skipped duplicate trigger."
                Write-ADOKStep "$targetName : Already in progress ($($record.SccmEvaluationState))"
            }
            elseif ([int]$targetUpdate.EvaluationState -in 8, 9, 10) {
                $record.Status  = 'PendingReboot'
                $record.Details = "SCCM reports '$($record.SccmEvaluationState)'. Restart required to complete installation."
                Write-ADOKWarn "$targetName : Pending reboot ($($record.SccmEvaluationState))"
            }
            else {
                # Trigger SCCM InstallUpdates (gated by ShouldProcess / -WhatIf).
                if ($PSCmdlet.ShouldProcess($targetName, "Install SCCM update $kbNormal (ArticleID $kbNumeric)")) {
                    $invokeResult = Invoke-CimMethod -CimSession $cimSession `
                        -Namespace 'root/ccm/ClientSDK' `
                        -ClassName 'CCM_SoftwareUpdatesManager' `
                        -MethodName 'InstallUpdates' `
                        -Arguments @{ CCMUpdates = [Microsoft.Management.Infrastructure.CimInstance[]]@($targetUpdate) } `
                        -ErrorAction Stop

                    $record.ReturnValue = $invokeResult.ReturnValue
                    if ($invokeResult.ReturnValue -eq 0) {
                        $record.Status  = 'InstallTriggered'
                        $record.Details = "InstallUpdates accepted (ReturnValue=0). Re-run Get-ADUpdateComplianceReport after installation completes."
                        Write-ADOKOk "$targetName : Install triggered for $kbNormal (ReturnValue=0)"
                    }
                    else {
                        $record.Status  = 'TriggerFailed'
                        $record.Details = "InstallUpdates returned non-zero ReturnValue=$($invokeResult.ReturnValue)."
                        Write-ADOKWarn "$targetName : InstallUpdates returned $($invokeResult.ReturnValue)"
                    }
                }
                else {
                    $record.Status  = 'WhatIf'
                    $record.Details = "Skipped under -WhatIf/-Confirm. Update is available in SCCM (state: $($record.SccmEvaluationState))."
                }
            }

            # Optional reboot ONLY when explicitly requested and reboot is already pending.
            if ($AllowReboot -and $osPendingReboot -and $record.Status -notin @('WhatIf', 'InstallTriggered', 'AlreadyInProgress')) {
                if ($PSCmdlet.ShouldProcess($targetName, "Reboot computer to finish $kbNormal installation")) {
                    $osInstance = Get-CimInstance -CimSession $cimSession -ClassName 'Win32_OperatingSystem' -ErrorAction Stop
                    $rebootResult = Invoke-CimMethod -InputObject $osInstance -MethodName 'Reboot' -ErrorAction Stop
                    if ($rebootResult.ReturnValue -eq 0) {
                        $record.RebootAction = 'RebootInitiated'
                        Write-ADOKWarn "$targetName : Reboot initiated (-AllowReboot)."
                    }
                    else {
                        $record.RebootAction = "RebootFailed($($rebootResult.ReturnValue))"
                        Write-ADOKWarn "$targetName : Reboot method returned $($rebootResult.ReturnValue)."
                    }
                }
                else {
                    $record.RebootAction = 'WhatIf'
                }
            }
            elseif ($osPendingReboot -and $AllowReboot -and $record.Status -in @('InstallTriggered', 'AlreadyInProgress')) {
                $record.RebootAction = 'Deferred (install in progress)'
                Write-ADOKWarn "$targetName : Reboot deferred so the running installation is not interrupted."
            }
            elseif ($osPendingReboot -and -not $AllowReboot) {
                $record.RebootAction = 'None (operator-controlled)'
            }
        }
        catch {
            $record.Status  = 'Error'
            $record.Details = $_.Exception.Message
            Write-ADOKWarn "$targetName : Error - $($_.Exception.Message)"
        }
        finally {
            if ($cimSession) { Remove-CimSession -CimSession $cimSession -WhatIf:$false -Confirm:$false }
        }

        $results.Add([PSCustomObject]$record)
    }

    # ============ EXPORT ============

    if (-not [string]::IsNullOrWhiteSpace($OutputFolder)) {
        $exportPath = Join-Path $OutputFolder ("$(Get-Date -Format 'yyyy-MM-dd_HHmmss')_InstallUpdate_{0}.csv" -f $kbNormal)
        if ($PSCmdlet.ShouldProcess($exportPath, 'Write remediation CSV log')) {
            if (-not (Test-Path -LiteralPath $OutputFolder)) {
                New-Item -ItemType Directory -Path $OutputFolder -Force | Out-Null
            }
            # -NoTypeInformation only on 5.1; PowerShell 7 never writes type info and 7.7+ warns it is obsolete.
            $csvTypeInfo = if ($PSVersionTable.PSVersion.Major -lt 6) { @{ NoTypeInformation = $true } } else { @{} }
            try {
                $results | Export-Csv -LiteralPath $exportPath @csvTypeInfo -ErrorAction Stop
                Write-ADOKOk "Remediation log exported to: $exportPath"
            }
            catch {
                Write-ADOKLog -Level ERROR -Message "Failed to export remediation log to '$exportPath': $($_.Exception.Message)"
                Write-Error "Failed to export remediation log to '$exportPath': $($_.Exception.Message)"
            }
        }
    }

    # ============ SUMMARY ============

    $triggeredCount = @($results | Where-Object { $_.Status -eq 'InstallTriggered' }).Count
    $installedCount = @($results | Where-Object { $_.AlreadyInstalled -eq $true }).Count
    $pendingCount   = @($results | Where-Object { $_.PendingReboot -eq 'True' }).Count
    $errorCount     = @($results | Where-Object { $_.Status -in @('Error', 'TriggerFailed', 'Offline', 'NotAvailableInSCCM') }).Count

    Write-Host "`n===== REMEDIATION SUMMARY ($kbNormal) =====" -ForegroundColor Cyan
    Write-Host "  Total Computers      : $($results.Count)"
    Write-Host "  Install Triggered    : $triggeredCount" -ForegroundColor Green
    Write-Host "  Already Installed    : $installedCount" -ForegroundColor Green
    Write-Host "  Pending Reboot       : $pendingCount" -ForegroundColor Yellow
    Write-Host "  Offline/Unavailable  : $errorCount" -ForegroundColor $(if ($errorCount -gt 0) { 'Yellow' } else { 'Green' })

    return $results
    }
    catch { Write-ADOKLog -Level ERROR -Message "$_"; throw }
    finally { Stop-ADOKLog }
}
