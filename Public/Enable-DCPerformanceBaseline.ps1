function Enable-DCPerformanceBaseline {
<#
.SYNOPSIS
    Deploys a performance baseline Data Collector Set across all domain controllers.

.DESCRIPTION
    Remotely creates and starts a logman Data Collector Set on every DC in the domain.
    Collects key performance counters including CPU, memory, disk, network, and NTDS/LDAP
    metrics at 5-minute intervals. Output is stored locally on each DC under
    C:\PerfLogs\DC_Baseline\ in a circular binary log capped at 500MB.

    Writes a small deployment script to each DC over SMB (C$) and launches it via
    WMI Win32_Process - no PSRemoting/WinRM required. The deployment script runs
    logman locally on the DC and records logman's real exit code and console output
    to a result file, which this function reads back over SMB so the reported
    success/failure/already-exists status reflects what logman actually did rather
    than a guess based on the WMI process-creation return code.

    Safe to re-run - reports "already exists"/"already running" from logman's own
    output rather than erroring out.

.EXAMPLE
    Enable-DCPerformanceBaseline
    Deploys the baseline collector to all DCs in the current domain.

.NOTES
    Author:   K Shankar R Karanth
    Website:  https://karanth.ovh
    Version:  2.1
    Run as Domain Admin or equivalent with WMI/DCOM and SMB (C$) access to all DCs.
    Read-only against AD; makes changes on each DC's local filesystem and starts a
    local performance-monitoring service (Data Collector Set) on each DC.
    Runs on Windows PowerShell 5.1 and PowerShell 7.x (Windows). WinRM is not used.
    The deployment script on each DC runs under Windows PowerShell (powershell.exe).

    Version 2.1 changes (2026-11-28):
    - The remote launch used the [WMIClass] type accelerator, which does not
      exist in PowerShell 7. It now calls Win32_Process.Create with
      Invoke-CimMethod over a DCOM CIM session (no WinRM).
    - New-Item no longer uses -LiteralPath (not a New-Item parameter; it
      failed whenever the C:\PerfLogs\DC_Baseline folder did not exist, both
      on this machine and inside the deployment script on the DC).
#>

    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    param()

    Set-StrictMode -Version Latest
    $null = Start-ADOKLog -FunctionName 'Enable-DCPerformanceBaseline' -BoundParameters $PSBoundParameters -IsWhatIf ([bool]$WhatIfPreference)
    try {
    $ResultWaitSeconds = 30
    $remoteLogFolder = 'C:\PerfLogs\DC_Baseline'
    $remoteScriptPath = "$remoteLogFolder\Deploy-Baseline.ps1"

    # This becomes a real .ps1 file on the target DC, so normal PowerShell line
    # continuation and quoting work as expected - no WMI command-line escaping needed.
    $deployScriptContent = @'
$ErrorActionPreference = 'Stop'
$logFolder  = 'C:\PerfLogs\DC_Baseline'
$resultPath = Join-Path $logFolder 'Deploy-Baseline.result.json'

$result = [ordered]@{
    FolderReady             = $false
    CollectorCreateExitCode = $null
    CollectorCreateOutput   = $null
    CollectorStartExitCode  = $null
    CollectorStartOutput    = $null
    Error                   = $null
}

try {
    if (-not (Test-Path -LiteralPath $logFolder)) {
        New-Item -ItemType Directory -Path $logFolder -Force | Out-Null
    }
    $result.FolderReady = $true

    $null = & logman.exe query DC_Baseline_Monitoring 2>&1
    $exists = $LASTEXITCODE -eq 0
    $createOutput = if ($exists) { 'Already exists' } else { & logman.exe create counter DC_Baseline_Monitoring `
        -c "\Processor(_Total)\% Processor Time" `
           "\Memory\Available MBytes" `
           "\Memory\Pages/sec" `
           "\LogicalDisk(_Total)\% Free Space" `
           "\PhysicalDisk(_Total)\Disk Reads/sec" `
           "\PhysicalDisk(_Total)\Disk Writes/sec" `
           "\Network Interface(*)\Bytes Total/sec" `
           "\NTDS\LDAP Searches/sec" `
           "\NTDS\DS Directory Reads/sec" `
           "\NTDS\DS Directory Writes/sec" `
        -si 00:05:00 `
        -o "C:\PerfLogs\DC_Baseline\DC_Baseline_Monitoring" `
        -f bincirc `
        -max 500 `
        -v mmddhhmm `
        -cnf 01:00:00 2>&1 | Out-String }
    $result.CollectorCreateExitCode = if ($exists) { 0 } else { $LASTEXITCODE }
    $result.CollectorCreateOutput   = $createOutput.Trim()

    $startOutput = & logman.exe start DC_Baseline_Monitoring 2>&1 | Out-String
    # -2147020576 is what logman returns for a collector that is already running.
    $result.CollectorStartExitCode = if ($exists -and $LASTEXITCODE -eq -2147020576) { 0 } else { $LASTEXITCODE }
    $result.CollectorStartOutput   = $startOutput.Trim()
}
catch {
    $result.Error = $_.Exception.Message
}
finally {
    ($result | ConvertTo-Json) | Set-Content -LiteralPath $resultPath -Encoding UTF8
}
'@

    $DomainControllers = Get-ADDomainController -Filter * | Select-Object -ExpandProperty HostName

    foreach ($DC in $DomainControllers) {
        Write-Host "`nConfiguring $DC..." -ForegroundColor Cyan

        if (-not $PSCmdlet.ShouldProcess($DC, 'Deploy and start performance baseline Data Collector Set')) {
            continue
        }

        try {
            $uncLogFolder   = "\\$DC\C$\PerfLogs\DC_Baseline"
            $uncScriptPath  = "\\$DC\C$\PerfLogs\DC_Baseline\Deploy-Baseline.ps1"
            $uncResultPath  = "\\$DC\C$\PerfLogs\DC_Baseline\Deploy-Baseline.result.json"

            if (Test-Path -LiteralPath $uncResultPath) {
                Remove-Item -LiteralPath $uncResultPath -Force -ErrorAction SilentlyContinue
            }
            if (-not (Test-Path -LiteralPath $uncLogFolder)) {
                New-Item -ItemType Directory -Path $uncLogFolder -Force | Out-Null
            }
            Set-Content -LiteralPath $uncScriptPath -Value $deployScriptContent -Encoding UTF8 -Force

            # Win32_Process.Create over a DCOM CIM session. The [WMIClass]
            # accelerator used before does not exist in PowerShell 7, and
            # Invoke-CimMethod -ComputerName alone would use WSMan/WinRM.
            $launch = $null
            $cimSession = $null
            try {
                $cimSession = New-ADOKDcomCimSession -ComputerName $DC
                $launch = Invoke-CimMethod -CimSession $cimSession -ClassName Win32_Process -MethodName Create `
                    -Arguments @{ CommandLine = "powershell.exe -NonInteractive -ExecutionPolicy Bypass -File `"$remoteScriptPath`"" } -ErrorAction Stop
            }
            finally {
                if ($cimSession) { Remove-CimSession -CimSession $cimSession -WhatIf:$false -Confirm:$false }
            }
            if ($launch.ReturnValue -ne 0) {
                Write-ADOKWarning "  [WARN] Could not launch deployment process on $DC (WMI ReturnValue: $($launch.ReturnValue))"
                continue
            }

            $waited = 0
            $pollIntervalSeconds = 2
            while (-not (Test-Path -LiteralPath $uncResultPath) -and $waited -lt $ResultWaitSeconds) {
                Start-Sleep -Seconds $pollIntervalSeconds
                $waited += $pollIntervalSeconds
            }

            if (-not (Test-Path -LiteralPath $uncResultPath)) {
                Write-ADOKWarning "  [WARN] Timed out after $ResultWaitSeconds second(s) waiting for deployment result from $DC"
                continue
            }

            $deployResult = Get-Content -LiteralPath $uncResultPath -Raw | ConvertFrom-Json

            if ($deployResult.Error) {
                Write-ADOKWarning "  [WARN] Deployment script reported an error on $DC : $($deployResult.Error)"
                continue
            }

            if ($deployResult.CollectorCreateExitCode -eq 0) {
                Write-Host "  [OK] Data Collector Set present on $DC"
            }
            else {
                Write-ADOKWarning "  [WARN] logman create exited $($deployResult.CollectorCreateExitCode) on $DC : $($deployResult.CollectorCreateOutput)"
            }

            if ($deployResult.CollectorStartExitCode -eq 0) {
                Write-ADOKLog -Message "Data Collector Set running on $DC"
                Write-Host "  [OK] Data Collector Set running on $DC"
            }
            else {
                Write-ADOKWarning "  [WARN] logman start exited $($deployResult.CollectorStartExitCode) on $DC : $($deployResult.CollectorStartOutput)"
            }
        }
        catch {
            Write-ADOKLog -Level ERROR -Message "Failed to contact $DC : $_"
            Write-Error "Failed to contact $DC : $_"
        }
    }

    Write-Host "`nDone. Review warnings above for any DCs that need attention." -ForegroundColor Cyan
    }
    catch { Write-ADOKLog -Level ERROR -Message "$_"; throw }
    finally { Stop-ADOKLog }
}
