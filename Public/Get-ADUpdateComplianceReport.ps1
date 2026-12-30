function Get-ADUpdateComplianceReport {
<#
.SYNOPSIS
    Checks installation status of a specific KB update across computers in an
    Active Directory OU and generates a user-friendly HTML/CSV compliance report
    with optional email delivery.

.DESCRIPTION
    Prompts interactively for the target OU distinguished name and KB Article ID
    when -SearchBase or -KBId are not supplied as parameters, making it easy to
    run ad-hoc during out-of-band patch cycles while remaining scriptable for
    unattended execution.

    Connects to each reachable computer over an explicit DCOM CIM session
    (RPC TCP 135 + dynamic RPC) - no WinRM/PSRemoting is used or required.

    Combines three signals per computer:
      1. Win32_QuickFixEngineering (whether Windows reports the KB as installed).
      2. SCCM/ConfigMgr client SDK (root/ccm/ClientSDK:CCM_SoftwareUpdate) for
         compliance state and granular EvaluationState (downloading, installing,
         waiting for maintenance window, failed, pending reboot).
      3. OS pending-reboot registry checks (StdRegProv: CBS RebootPending,
         Windows Update RebootRequired, PendingFileRenameOperations).

    Every host is isolated in its own try/catch so offline or inaccessible
    machines never abort the rest of the report. Writes a polished, self-contained
    HTML report and CSV export to C:\ADOpsKit\Reports\Get-ADUpdateComplianceReport\
    by default. When -SmtpServer, -From, and -To are supplied, emails the HTML
    report inline with the CSV attached (gated by ShouldProcess / -WhatIf).

    Read-only against Active Directory and target endpoints.

.PARAMETER SearchBase
    Distinguished name of the Active Directory OU containing target computers,
    for example 'OU=Servers,DC=contoso,DC=com'. Prompts interactively if omitted.

.PARAMETER KBId
    Knowledge Base identifier to check, with or without the 'KB' prefix
    (for example 'KB5050009' or '5050009'). Prompts interactively if omitted.

.PARAMETER IncludeDisabled
    Include disabled AD computer accounts when enumerating the target OU.

.PARAMETER TimeoutSeconds
    TCP port 135 pre-flight timeout in seconds per computer. Default is 3.

.PARAMETER OutputFolder
    Folder where the HTML and CSV compliance reports are written.
    Defaults to C:\ADOpsKit\Reports\Get-ADUpdateComplianceReport.

.PARAMETER Credential
    Optional credential for DCOM CIM sessions to remote computers.

.PARAMETER SmtpServer
    Optional SMTP relay hostname. When provided, sends the user-friendly HTML
    report via email with the CSV attached. Requires -From and -To.

.PARAMETER SmtpPort
    SMTP server port. Default is 25.

.PARAMETER From
    Sender email address for email delivery.

.PARAMETER To
    One or more recipient email addresses for email delivery.

.PARAMETER Subject
    Optional custom email subject. Defaults to a friendly summary containing
    the KB ID and compliance percentage.

.PARAMETER UseSsl
    Enable TLS/SSL when connecting to the SMTP server.

.PARAMETER SmtpCredential
    Optional credential for authenticated SMTP submission.

.EXAMPLE
    Get-ADUpdateComplianceReport
    Prompts interactively for the target OU and KB ID, checks every computer in
    the OU, and saves HTML + CSV reports locally.

.EXAMPLE
    Get-ADUpdateComplianceReport -SearchBase 'OU=Servers,DC=contoso,DC=com' -KBId 'KB5050009' -SmtpServer 'smtp.contoso.com' -From 'adops@contoso.com' -To 'ops-team@contoso.com'
    Runs unattended for KB5050009 and emails the HTML compliance report with CSV attached.

.OUTPUTS
    [PSCustomObject] with ComputerName, OperatingSystem, Status, QfeInstalled,
    SccmState, PendingReboot, InstalledOn, Notes, CheckedAt.

.NOTES
    Author:   K Shankar R Karanth
    Website:  https://karanth.ovh
    Version:  1.0
    Type:     Read-only against AD and target endpoints (sending email is gated
              by ShouldProcess / -WhatIf).
    AD Tier:  Tier 0 when scanning Domain Controllers / identity servers;
              Tier 1 when scanning member servers; Tier 2 for workstations.
    Requires: ActiveDirectory RSAT module (loaded at runtime) and DCOM read
              access on target computers. SCCM client is optional (hosts without
              it still report Win32_QuickFixEngineering and PendingReboot).
              WinRM/PSRemoting is not used.
    CLM Note: Uses Test-ADOKTcpPort (System.Net.Sockets.TcpClient), which requires
              FullLanguage or WDAC/AppLocker allow-listing under CLM.
    Runs on Windows PowerShell 5.1 and PowerShell 7.x (Windows).
#>

    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Low')]
    param(
        [string]$SearchBase,

        [string]$KBId,

        [switch]$IncludeDisabled,

        [ValidateRange(1, 60)]
        [int]$TimeoutSeconds = 3,

        [string]$OutputFolder = 'C:\ADOpsKit\Reports\Get-ADUpdateComplianceReport',

        [System.Management.Automation.PSCredential]$Credential,

        [string]$SmtpServer,

        [ValidateRange(1, 65535)]
        [int]$SmtpPort = 25,

        [string]$From,

        [string[]]$To,

        [string]$Subject,

        [switch]$UseSsl,

        [System.Management.Automation.PSCredential]$SmtpCredential
    )

    Set-StrictMode -Version Latest
    $null = Start-ADOKLog -FunctionName 'Get-ADUpdateComplianceReport' -BoundParameters $PSBoundParameters -IsWhatIf ([bool]$WhatIfPreference)
    try {

    # ============ CONFIGURATION & INPUT PROMPTING ============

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

    # Validate SMTP inputs upfront before scanning computers.
    if (-not [string]::IsNullOrWhiteSpace($SmtpServer)) {
        if ([string]::IsNullOrWhiteSpace($From)) {
            throw 'Email delivery requires -From when -SmtpServer is specified.'
        }
        $cleanTo = @($To | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($cleanTo.Count -eq 0) {
            throw 'Email delivery requires at least one recipient in -To when -SmtpServer is specified.'
        }
    }

    $statusSortOrder = @{
        'Failed'                 = 1
        'Error'                  = 2
        'Missing'                = 3
        'InstalledPendingReboot' = 4
        'WaitingWindow'          = 5
        'Installing'             = 6
        'Offline'                = 7
        'Installed'              = 8
    }

    function Get-StatusBadgeHtml {
        param([string]$Status)
        $label = ConvertTo-ADOKXmlEscaped $Status
        $style = 'display:inline-block;padding:3px 9px;border-radius:12px;font-size:11px;font-weight:600;'
        switch ($Status) {
            'Installed'              { return "<span style='${style}background:#d1fae5;color:#065f46;'>Installed</span>" }
            'InstalledPendingReboot' { return "<span style='${style}background:#fef3c7;color:#92400e;'>Pending Reboot</span>" }
            'Installing'             { return "<span style='${style}background:#dbeafe;color:#1e40af;'>Installing</span>" }
            'WaitingWindow'          { return "<span style='${style}background:#e0e7ff;color:#3730a3;'>Waiting Window</span>" }
            'Missing'                { return "<span style='${style}background:#fee2e2;color:#991b1b;'>Missing</span>" }
            'Failed'                 { return "<span style='${style}background:#fecaca;color:#7f1d1d;'>Failed</span>" }
            'Offline'                { return "<span style='${style}background:#e5e7eb;color:#374151;'>Offline</span>" }
            default                  { return "<span style='${style}background:#fde68a;color:#78350f;'>$label</span>" }
        }
    }

    # ============ DISCOVER TARGET COMPUTERS ============

    Import-Module ActiveDirectory -ErrorAction Stop

    Write-ADOKStep "Enumerating computers in OU '$SearchBase'..."
    $adFilter = if ($IncludeDisabled) { '*' } else { 'Enabled -eq $true' }
    $computers = @(Get-ADComputer -SearchBase $SearchBase -Filter $adFilter -Properties DNSHostName, OperatingSystem, Enabled -ErrorAction Stop |
        Sort-Object Name)

    if ($computers.Count -eq 0) {
        Write-ADOKLog -Level ERROR -Message "No computers were found in OU '$SearchBase'. Compliance report was not generated."
        Write-Error "No computers were found in OU '$SearchBase'. Compliance report was not generated."
        return
    }

    Write-ADOKOk "Found $($computers.Count) computer(s). Checking status for $kbNormal..."

    # ============ MAIN ============

    $results   = [System.Collections.Generic.List[PSCustomObject]]::new()
    $checkedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')

    foreach ($computer in $computers) {
        $targetName = if (-not [string]::IsNullOrWhiteSpace($computer.DNSHostName)) {
            [string]$computer.DNSHostName
        }
        else {
            [string]$computer.Name
        }
        $osName = if ($computer.PSObject.Properties['OperatingSystem'] -and $computer.OperatingSystem) {
            [string]$computer.OperatingSystem
        }
        else {
            'Unknown'
        }

        Write-ADOKStep "Checking $targetName..."

        $record = [ordered]@{
            ComputerName    = $targetName
            OperatingSystem = $osName
            Status          = 'Error'
            QfeInstalled    = 'Unknown'
            SccmState       = 'NotQueried'
            PendingReboot   = 'Unknown'
            InstalledOn     = ''
            Notes           = ''
            CheckedAt       = $checkedAt
        }

        if (-not (Test-ADOKTcpPort -ComputerName $targetName -Port 135 -TimeoutSeconds $TimeoutSeconds)) {
            $record.Status = 'Offline'
            $record.Notes  = "Unreachable (TCP port 135 timed out after ${TimeoutSeconds}s)."
            Write-ADOKWarn "$targetName : Offline"
            $results.Add([PSCustomObject]$record)
            continue
        }

        $cimSession = $null
        try {
            # Explicit DCOM CIM session (no WinRM/WSMan).
            $cimSession = New-ADOKDcomCimSession -ComputerName $targetName -Credential $Credential

            # 1. Win32_QuickFixEngineering check
            $qfeFound = $false
            $qfeError = ''
            try {
                $qfeMatches = @(Get-CimInstance -CimSession $cimSession -ClassName 'Win32_QuickFixEngineering' `
                    -Filter "HotFixID='$kbNormal'" -ErrorAction Stop)
                if ($qfeMatches.Count -gt 0) {
                    $qfeFound = $true
                    $record.QfeInstalled = 'True'
                    if ($qfeMatches[0].PSObject.Properties['InstalledOn'] -and $qfeMatches[0].InstalledOn) {
                        $record.InstalledOn = [string]$qfeMatches[0].InstalledOn
                    }
                }
                else {
                    $record.QfeInstalled = 'False'
                }
            }
            catch {
                $record.QfeInstalled = 'Unknown'
                $qfeError = "QFE query failed: $($_.Exception.Message)"
            }

            # 2. SCCM client SDK check (isolated so non-SCCM hosts still report QFE status)
            $sccmInstalled = $false
            $sccmStateCode = $null
            try {
                $sccmUpdates = @(Get-CimInstance -CimSession $cimSession -Namespace 'root/ccm/ClientSDK' `
                    -ClassName 'CCM_SoftwareUpdate' -Filter "ArticleID='$kbNumeric'" -ErrorAction Stop)
                if ($sccmUpdates.Count -gt 0) {
                    $update = $sccmUpdates[0]
                    $sccmStateCode = [int]$update.EvaluationState
                    $sccmInstalled = ([int]$update.ComplianceState -eq 1)
                    $record.SccmState = Get-ADOKSccmEvalStateName -StateCode $sccmStateCode
                }
                else {
                    $record.SccmState = 'NotFound'
                }
            }
            catch {
                $record.SccmState = 'ClientUnavailable'
                Write-Verbose "SCCM query unavailable on $targetName : $($_.Exception.Message)"
            }

            # 3. Pending reboot check via StdRegProv
            $pendingReboot = $false
            try {
                $pendingReboot = Test-ADOKPendingReboot -CimSession $cimSession
                $record.PendingReboot = [string]$pendingReboot
            }
            catch {
                $record.PendingReboot = 'Unknown'
                Write-ADOKWarning "Pending reboot check failed on $targetName : $($_.Exception.Message)"
            }

            if ($null -ne $sccmStateCode -and $sccmStateCode -in 8, 9, 10) {
                $pendingReboot = $true
                $record.PendingReboot = 'True'
            }

            # 4. Synthesize human-friendly status
            $isInstalled = ($qfeFound -or $sccmInstalled)
            if ($qfeError -and $record.SccmState -in @('ClientUnavailable', 'NotFound')) {
                $record.Status = 'Error'
                $record.Notes  = $qfeError
            }
            elseif ($isInstalled -and $pendingReboot) {
                $record.Status = 'InstalledPendingReboot'
                $record.Notes  = "$kbNormal is installed; restart required to finish activation."
            }
            elseif ($isInstalled -and $record.PendingReboot -eq 'Unknown') {
                $record.Status = 'Installed'
                $record.Notes  = "$kbNormal is installed. Whether a reboot is pending could not be checked."
            }
            elseif ($isInstalled) {
                $record.Status = 'Installed'
                $record.Notes  = "$kbNormal is installed and no reboot is pending."
            }
            elseif ($null -ne $sccmStateCode -and $sccmStateCode -in 8, 9, 10) {
                $record.Status = 'InstalledPendingReboot'
                $record.Notes  = "SCCM reports '$($record.SccmState)'. Restart required."
            }
            elseif ($null -ne $sccmStateCode -and $sccmStateCode -eq 13) {
                $record.Status = 'Failed'
                $record.Notes  = "SCCM reported installation failure (EvaluationState=13). Check UpdatesDeployment.log."
            }
            elseif ($null -ne $sccmStateCode -and $sccmStateCode -in 2, 3, 4, 5, 6, 7, 11) {
                $record.Status = 'Installing'
                $record.Notes  = "Installation is in progress (SCCM state: $($record.SccmState))."
            }
            elseif ($null -ne $sccmStateCode -and $sccmStateCode -in 14, 15, 16, 17, 18, 19, 20, 21, 22, 23) {
                $record.Status = 'WaitingWindow'
                $record.Notes  = "Update is queued by SCCM (state: $($record.SccmState))."
            }
            else {
                $record.Status = 'Missing'
                $record.Notes  = if ($record.SccmState -eq 'NotFound') {
                    "$kbNormal is not installed and was not found in Software Center."
                }
                elseif ($record.SccmState -eq 'ClientUnavailable') {
                    "$kbNormal is not installed (SCCM client unavailable on host)."
                }
                else {
                    "$kbNormal is available in SCCM (state: $($record.SccmState)) and awaiting install."
                }
            }

            if ($qfeError -and -not $record.Notes.Contains($qfeError)) {
                $record.Notes = "$($record.Notes) [$qfeError]".Trim()
            }

            Write-ADOKOk "$targetName : $($record.Status)"
        }
        catch {
            $record.Status = 'Error'
            $record.Notes  = $_.Exception.Message
            Write-ADOKWarn "$targetName : Error - $($_.Exception.Message)"
        }
        finally {
            if ($cimSession) { Remove-CimSession -CimSession $cimSession }
        }

        $results.Add([PSCustomObject]$record)
    }

    # Sort with action-needed computers first so readers see problems immediately.
    $sortedResults = @($results | Sort-Object @{ Expression = {
        if ($statusSortOrder.ContainsKey($_.Status)) { $statusSortOrder[$_.Status] } else { 99 }
    } }, ComputerName)

    # ============ METRICS & HTML REPORT ============

    $totalCount          = $sortedResults.Count
    $installedCount      = @($sortedResults | Where-Object { $_.Status -eq 'Installed' }).Count
    $pendingRebootCount  = @($sortedResults | Where-Object { $_.Status -eq 'InstalledPendingReboot' }).Count
    $missingCount        = @($sortedResults | Where-Object { $_.Status -eq 'Missing' }).Count
    $installingCount     = @($sortedResults | Where-Object { $_.Status -in @('Installing', 'WaitingWindow') }).Count
    $failedCount         = @($sortedResults | Where-Object { $_.Status -eq 'Failed' }).Count
    $offlineOrErrorCount = @($sortedResults | Where-Object { $_.Status -in @('Offline', 'Error') }).Count

    $compliantCount = $installedCount + $pendingRebootCount
    $compliancePct  = if ($totalCount -gt 0) { [math]::Round(($compliantCount / $totalCount) * 100, 1) } else { 0 }
    $barColor       = if ($compliancePct -ge 95) { '#10b981' } elseif ($compliancePct -ge 75) { '#f59e0b' } else { '#ef4444' }

    $tableRows = foreach ($row in $sortedResults) {
        $badge = Get-StatusBadgeHtml -Status $row.Status
        @"
<tr>
  <td style='padding:8px 10px;border-bottom:1px solid #e5e7eb;font-weight:600;color:#111827;'>$(ConvertTo-ADOKXmlEscaped $row.ComputerName)</td>
  <td style='padding:8px 10px;border-bottom:1px solid #e5e7eb;color:#374151;'>$(ConvertTo-ADOKXmlEscaped $row.OperatingSystem)</td>
  <td style='padding:8px 10px;border-bottom:1px solid #e5e7eb;'>$badge</td>
  <td style='padding:8px 10px;border-bottom:1px solid #e5e7eb;text-align:center;color:#374151;'>$(ConvertTo-ADOKXmlEscaped $row.PendingReboot)</td>
  <td style='padding:8px 10px;border-bottom:1px solid #e5e7eb;color:#374151;'>$(ConvertTo-ADOKXmlEscaped $row.SccmState)</td>
  <td style='padding:8px 10px;border-bottom:1px solid #e5e7eb;color:#4b5563;'>$(ConvertTo-ADOKXmlEscaped $row.Notes)</td>
</tr>
"@
    }

    $escapedOu = ConvertTo-ADOKXmlEscaped $SearchBase
    $escapedKb = ConvertTo-ADOKXmlEscaped $kbNormal

    $htmlBody = @"
<!DOCTYPE html>
<html lang="en">
<head><meta charset="utf-8"><title>Update Compliance Report - $escapedKb</title></head>
<body style='margin:0;padding:20px;background-color:#f3f4f6;font-family:Segoe UI,Tahoma,Geneva,Verdana,sans-serif;color:#111827;'>
  <div style='max-width:1060px;margin:0 auto;background:#ffffff;border-radius:8px;overflow:hidden;border:1px solid #e5e7eb;'>
    <div style='background:#1e3a8a;color:#ffffff;padding:22px 26px;'>
      <h1 style='margin:0;font-size:20px;font-weight:600;'>Windows Update Compliance Report &mdash; $escapedKb</h1>
      <p style='margin:6px 0 0;font-size:13px;color:#dbeafe;'>OU: $escapedOu &nbsp;|&nbsp; Checked: $checkedAt</p>
    </div>

    <div style='padding:22px 26px;'>
      <div style='margin-bottom:18px;'>
        <div style='font-size:13px;color:#374151;margin-bottom:6px;'>
          Overall compliance (installed or waiting only for reboot): <strong>$compliancePct%</strong> ($compliantCount of $totalCount computers)
        </div>
        <div style='width:100%;height:14px;background:#e5e7eb;border-radius:7px;overflow:hidden;'>
          <div style='width:$compliancePct%;height:14px;background:$barColor;'></div>
        </div>
      </div>

      <table width='100%' cellpadding='0' cellspacing='0' style='border-collapse:separate;border-spacing:8px 0;margin:0 -8px 20px;'>
        <tr>
          <td style='background:#f9fafb;border:1px solid #e5e7eb;border-radius:6px;padding:12px;text-align:center;'>
            <div style='font-size:22px;font-weight:700;color:#111827;'>$totalCount</div>
            <div style='font-size:11px;color:#6b7280;text-transform:uppercase;'>Total</div>
          </td>
          <td style='background:#ecfdf5;border:1px solid #a7f3d0;border-radius:6px;padding:12px;text-align:center;'>
            <div style='font-size:22px;font-weight:700;color:#065f46;'>$installedCount</div>
            <div style='font-size:11px;color:#065f46;text-transform:uppercase;'>Installed</div>
          </td>
          <td style='background:#fffbeb;border:1px solid #fde68a;border-radius:6px;padding:12px;text-align:center;'>
            <div style='font-size:22px;font-weight:700;color:#92400e;'>$pendingRebootCount</div>
            <div style='font-size:11px;color:#92400e;text-transform:uppercase;'>Pending Reboot</div>
          </td>
          <td style='background:#fef2f2;border:1px solid #fecaca;border-radius:6px;padding:12px;text-align:center;'>
            <div style='font-size:22px;font-weight:700;color:#991b1b;'>$missingCount</div>
            <div style='font-size:11px;color:#991b1b;text-transform:uppercase;'>Missing</div>
          </td>
          <td style='background:#eff6ff;border:1px solid #bfdbfe;border-radius:6px;padding:12px;text-align:center;'>
            <div style='font-size:22px;font-weight:700;color:#1e40af;'>$installingCount</div>
            <div style='font-size:11px;color:#1e40af;text-transform:uppercase;'>In Progress</div>
          </td>
          <td style='background:#fef2f2;border:1px solid #f87171;border-radius:6px;padding:12px;text-align:center;'>
            <div style='font-size:22px;font-weight:700;color:#7f1d1d;'>$failedCount</div>
            <div style='font-size:11px;color:#7f1d1d;text-transform:uppercase;'>Failed</div>
          </td>
          <td style='background:#f3f4f6;border:1px solid #d1d5db;border-radius:6px;padding:12px;text-align:center;'>
            <div style='font-size:22px;font-weight:700;color:#374151;'>$offlineOrErrorCount</div>
            <div style='font-size:11px;color:#4b5563;text-transform:uppercase;'>Offline / Error</div>
          </td>
        </tr>
      </table>

      <table width='100%' cellpadding='0' cellspacing='0' style='border-collapse:collapse;font-size:13px;'>
        <thead>
          <tr style='background:#f9fafb;border-bottom:2px solid #d1d5db;text-align:left;'>
            <th style='padding:9px 10px;'>Computer</th>
            <th style='padding:9px 10px;'>Operating System</th>
            <th style='padding:9px 10px;'>Status</th>
            <th style='padding:9px 10px;text-align:center;'>Pending Reboot</th>
            <th style='padding:9px 10px;'>SCCM State</th>
            <th style='padding:9px 10px;'>Notes</th>
          </tr>
        </thead>
        <tbody>
          $($tableRows -join "`n")
        </tbody>
      </table>

      <div style='margin-top:22px;padding:14px 16px;background:#f9fafb;border:1px solid #e5e7eb;border-radius:6px;font-size:12px;color:#4b5563;'>
        <strong style='color:#111827;'>What these statuses mean:</strong>
        <ul style='margin:6px 0 0;padding-left:18px;line-height:1.6;'>
          <li><strong>Installed</strong> &mdash; $escapedKb is confirmed installed and no restart is waiting.</li>
          <li><strong>Pending Reboot</strong> &mdash; The update has been applied; schedule a restart to finish activation.</li>
          <li><strong>Missing</strong> &mdash; The computer is online, but $escapedKb is not yet installed.</li>
          <li><strong>In Progress / Waiting Window</strong> &mdash; SCCM is downloading, installing, or waiting for a maintenance window.</li>
          <li><strong>Failed</strong> &mdash; SCCM reported an installation error; check <code>UpdatesDeployment.log</code> on the computer.</li>
          <li><strong>Offline / Error</strong> &mdash; The computer could not be reached over RPC/DCOM (TCP 135) or returned a query error.</li>
        </ul>
      </div>

      <p style='margin:16px 0 0;font-size:11px;color:#6b7280;'>
        Generated by ADOpsKit (<code>Get-ADUpdateComplianceReport</code>) &mdash; karanth.ovh. No WinRM/PSRemoting was used.
      </p>
    </div>
  </div>
</body>
</html>
"@

    # ============ EXPORT ============

    $dateStamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
    $htmlPath  = Join-Path $OutputFolder ("{0}_UpdateCompliance_{1}.html" -f $dateStamp, $kbNormal)
    $csvPath   = Join-Path $OutputFolder ("{0}_UpdateCompliance_{1}.csv" -f $dateStamp, $kbNormal)

    if (-not (Test-Path -LiteralPath $OutputFolder)) {
        New-Item -ItemType Directory -Path $OutputFolder -Force | Out-Null
    }
    $htmlBody | Out-File -LiteralPath $htmlPath -Encoding UTF8 -ErrorAction Stop

    # -NoTypeInformation only on 5.1; PowerShell 7 never writes type info and 7.7+ warns it is obsolete.
    $csvTypeInfo = if ($PSVersionTable.PSVersion.Major -lt 6) { @{ NoTypeInformation = $true } } else { @{} }
    $sortedResults | Export-Csv -LiteralPath $csvPath @csvTypeInfo -ErrorAction Stop

    Write-ADOKOk "HTML report saved to: $htmlPath"
    Write-ADOKOk "CSV report saved to:  $csvPath"

    # ============ EMAIL DELIVERY ============

    if (-not [string]::IsNullOrWhiteSpace($SmtpServer)) {
        $mailSubject = if ([string]::IsNullOrWhiteSpace($Subject)) {
            "Update Compliance Report: $kbNormal - $compliancePct% Compliant ($compliantCount/$totalCount)"
        }
        else {
            $Subject
        }
        $cleanTo = @($To | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })

        if ($PSCmdlet.ShouldProcess(($cleanTo -join ', '), "Send update compliance email for $kbNormal")) {
            try {
                $mailParams = @{
                    SmtpServer  = $SmtpServer
                    Port        = $SmtpPort
                    From        = $From
                    To          = $cleanTo
                    Subject     = $mailSubject
                    Body        = $htmlBody
                    BodyAsHtml  = $true
                    Attachments = $csvPath
                    Encoding    = ([System.Text.Encoding]::UTF8)
                    UseSsl      = $UseSsl.IsPresent
                    ErrorAction = 'Stop'
                }
                if ($SmtpCredential) { $mailParams['Credential'] = $SmtpCredential }
                Send-MailMessage @mailParams
                Write-ADOKOk "Email report sent to: $($cleanTo -join ', ')"
            }
            catch {
                Write-ADOKWarning "Failed to send update compliance email: $($_.Exception.Message). Local reports were still saved to '$OutputFolder'."
            }
        }
    }
    else {
        Write-ADOKStep "No -SmtpServer specified; skipped email delivery. Reports saved locally in '$OutputFolder'."
    }

    return $sortedResults
    }
    catch { Write-ADOKLog -Level ERROR -Message "$_"; throw }
    finally { Stop-ADOKLog }
}
