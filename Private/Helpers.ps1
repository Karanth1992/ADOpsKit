# ADOpsKit Private Helpers
# These functions are dot-sourced by ADOpsKit.psm1 and are NOT exported.

# ---------------------------------------------------------------------------
# TCP port testing (consolidates Test-TcpPortWithTimeout / Test-PortWithTimeout
# from Get-InsecureLDAPBinds and Test-DCPortHealth)
# ---------------------------------------------------------------------------

function Test-ADOKTcpPort {
    <#
    .SYNOPSIS
        Tests whether a TCP port is reachable with an async connection and timeout.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComputerName,

        [Parameter(Mandatory = $true)]
        [ValidateRange(1, 65535)]
        [int]$Port,

        [ValidateRange(1, 300)]
        [int]$TimeoutSeconds = 3
    )
    Set-StrictMode -Version Latest
    try {
        $tcp  = New-Object System.Net.Sockets.TcpClient
        $iar  = $tcp.BeginConnect($ComputerName, $Port, $null, $null)
        $wait = $iar.AsyncWaitHandle.WaitOne($TimeoutSeconds * 1000, $false)
        if (-not $wait) {
            $tcp.Close()
            return $false
        }
        $tcp.EndConnect($iar)
        $tcp.Close()
        return $true
    }
    catch { return $false }
}

# ---------------------------------------------------------------------------
# TCP port test that returns a rich result object
# (used by Get-ADArchitectureAssessment)
# ---------------------------------------------------------------------------

function Test-ADOKTcpPortDetail {
    <#
    .SYNOPSIS
        Tests a TCP port and returns a PSCustomObject with Open/Status/ResponseMs.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComputerName,

        [Parameter(Mandatory = $true)]
        [ValidateRange(1, 65535)]
        [int]$Port,

        [ValidateRange(100, 30000)]
        [int]$TimeoutMs = 1000
    )
    Set-StrictMode -Version Latest

    $started     = Get-Date
    $client      = New-Object System.Net.Sockets.TcpClient
    $asyncResult = $null

    try {
        $asyncResult = $client.BeginConnect($ComputerName, $Port, $null, $null)
        $connected   = $asyncResult.AsyncWaitHandle.WaitOne($TimeoutMs, $false)

        if (-not $connected) {
            return [pscustomobject]@{
                ComputerName = $ComputerName
                Port         = $Port
                Open         = $false
                Status       = 'ClosedOrFiltered'
                ResponseMs   = $null
                Error        = 'Connection timed out'
            }
        }

        $client.EndConnect($asyncResult)
        $elapsedMs = [int]((Get-Date) - $started).TotalMilliseconds

        return [pscustomobject]@{
            ComputerName = $ComputerName
            Port         = $Port
            Open         = $true
            Status       = 'Open'
            ResponseMs   = $elapsedMs
            Error        = ''
        }
    }
    catch {
        return [pscustomobject]@{
            ComputerName = $ComputerName
            Port         = $Port
            Open         = $false
            Status       = 'ClosedOrFiltered'
            ResponseMs   = $null
            Error        = $_.Exception.Message
        }
    }
    finally {
        if ($asyncResult -and $asyncResult.AsyncWaitHandle) {
            $asyncResult.AsyncWaitHandle.Close()
        }
        if ($client) { $client.Close() }
    }
}

# ---------------------------------------------------------------------------
# XML / HTML escaping
# (from Get-ADReplicationTopologyDiagram's Esc-Xml)
# ---------------------------------------------------------------------------

function ConvertTo-ADOKXmlEscaped {
    <#
    .SYNOPSIS
        Escapes a string for safe embedding in XML/HTML attribute or text content.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param([string]$s)
    Set-StrictMode -Version Latest
    $s -replace '&', '&amp;' -replace '<', '&lt;' -replace '>', '&gt;' -replace '"', '&quot;'
}

function ConvertTo-ADOKXPathStringLiteral {
    <#
    .SYNOPSIS
        Builds a safely-quoted XPath 1.0 string literal from an arbitrary value.
    .DESCRIPTION
        XPath 1.0 string literals have no escape character, so a value that
        contains the quote character being used to delimit it cannot simply be
        interpolated - doing so lets the value break out of the literal and
        alter the expression (e.g. a username like o'brien breaking a
        single-quoted FilterXPath filter). This picks whichever quote character
        the value doesn't contain; if it contains both, it falls back to
        concat() with each quote character emitted as its own single-character
        literal in the other quote style, per the standard XPath 1.0 pattern.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param([string]$Value)
    Set-StrictMode -Version Latest

    if ($null -eq $Value) { return "''" }
    if ($Value -notmatch "'") { return "'$Value'" }
    if ($Value -notmatch '"') { return "`"$Value`"" }

    $segments = $Value -split "'"
    $parts    = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $segments.Count; $i++) {
        if ($i -gt 0) { $parts.Add('"''"') }
        if ($segments[$i]) { $parts.Add("'$($segments[$i])'") }
    }
    return "concat($($parts -join ','))"
}

# ---------------------------------------------------------------------------
# Console step / status helpers
# (from Get-ADReplicationTopologyDiagram's Write-Step / Write-Ok / Write-Warn)
# ---------------------------------------------------------------------------

function Write-ADOKStep {
    <#
    .SYNOPSIS
        Writes a cyan [*] progress step to the host.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param([string]$M)
    Set-StrictMode -Version Latest
    Write-ADOKLog -Message $M
    Write-Host "  [*] $M" -ForegroundColor Cyan
}

function Write-ADOKOk {
    <#
    .SYNOPSIS
        Writes a green [+] success message to the host.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param([string]$M)
    Set-StrictMode -Version Latest
    Write-ADOKLog -Message $M
    Write-Host "  [+] $M" -ForegroundColor Green
}

function Write-ADOKWarn {
    <#
    .SYNOPSIS
        Writes a yellow [!] warning message to the host.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param([string]$M)
    Set-StrictMode -Version Latest
    Write-ADOKLog -Level WARN -Message $M
    Write-Host "  [!] $M" -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# LDAP helpers
# (from Get-ADReplicationTopologyDiagram)
# ---------------------------------------------------------------------------

function New-ADOKLdapSearcher {
    <#
    .SYNOPSIS
        Creates a System.DirectoryServices.DirectorySearcher bound to an LDAP path.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param(
        [string]   $Server,
        [string]   $BaseDN,
        [string]   $Filter,
        [string[]] $Props,
        [string]   $Scope = 'Subtree'
    )
    Set-StrictMode -Version Latest
    $entry    = [System.DirectoryServices.DirectoryEntry]::new("LDAP://$Server/$BaseDN")
    $searcher = [System.DirectoryServices.DirectorySearcher]::new($entry)
    $searcher.Filter      = $Filter
    $searcher.SearchScope = $Scope
    $searcher.PageSize    = 500
    foreach ($p in $Props) { [void]$searcher.PropertiesToLoad.Add($p) }
    $searcher
}

function Get-ADOKLdapAttr {
    <#
    .SYNOPSIS
        Reads a single string attribute from an LDAP distinguished name.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param([string]$Server, [string]$DN, [string]$Attr)
    Set-StrictMode -Version Latest
    try {
        $e = [System.DirectoryServices.DirectoryEntry]::new("LDAP://$Server/$DN")
        $e.RefreshCache([string[]]@($Attr))
        if ($e.Properties[$Attr].Count -gt 0) { [string]$e.Properties[$Attr][0] } else { '' }
    } catch { '' }
}

function ConvertFrom-ADOKDistinguishedName {
    <#
    .SYNOPSIS
        Converts a naming context like DC=corp,DC=contoso,DC=com to corp.contoso.com.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param([string]$DN)
    Set-StrictMode -Version Latest
    ($DN -split ',' | Where-Object { $_ -match '^DC=' } |
        ForEach-Object { ($_ -split '=', 2)[1] }) -join '.'
}

function Get-ADOKDcNameFromNtdsDN {
    <#
    .SYNOPSIS
        Extracts the DC short-name from an NTDS Settings distinguished name.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param([string]$DN)
    Set-StrictMode -Version Latest
    $m = [regex]::Match($DN, 'CN=NTDS Settings,CN=([^,]+)')
    if ($m.Success) { $m.Groups[1].Value } else { '' }
}

# ---------------------------------------------------------------------------
# Machine-scoped DPAPI secret protection
# (used by Register-ADOpsKitScheduledTasks and Register-ADDCDiagHealthMonitor
# so generated task scripts never contain a plaintext SMTP password)
# ---------------------------------------------------------------------------

function Protect-ADOKMachineSecret {
    <#
    .SYNOPSIS
        Encrypts a string with machine-scoped DPAPI and returns a Base64 blob.
    .NOTES
        Internal ADOpsKit helper. Not exported.
        DataProtectionScope LocalMachine: the blob can be decrypted by any
        principal on the SAME computer (including a task's run-as service
        account) but not on any other computer. This lets a generated task
        script carry a secret at rest without the plaintext ever touching
        disk. If the script is copied to another machine, re-run the
        registration function there to produce a new blob.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$PlainText
    )
    Set-StrictMode -Version Latest
    Add-Type -AssemblyName System.Security -ErrorAction Stop
    $protected = [System.Security.Cryptography.ProtectedData]::Protect(
        [System.Text.Encoding]::UTF8.GetBytes($PlainText),
        $null,
        [System.Security.Cryptography.DataProtectionScope]::LocalMachine
    )
    [Convert]::ToBase64String($protected)
}

# ---------------------------------------------------------------------------
# Bounded-timeout scriptblock execution
# (consolidates the runspace timeout wrapper previously duplicated in
# Invoke-ADRealtimeHeartbeat and Get-ADArchitectureAssessment)
# ---------------------------------------------------------------------------

function Invoke-ADOKWithTimeout {
    <#
    .SYNOPSIS
        Runs a scriptblock in a separate runspace with an enforced wall-clock
        timeout, so a blocking call (WMI/DCOM, SMB) cannot hang the caller past
        the configured bound.
    .DESCRIPTION
        Some remote calls used across ADOpsKit (WMI/DCOM service and hardware
        queries, SMB share checks) can hang far longer than a TCP-level timeout
        when a firewall silently drops packets rather than rejecting them. This
        helper bounds any such call to a wall-clock limit by running it in its
        own runspace and tearing it down if it doesn't complete in time.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [scriptblock]$ScriptBlock,

        [AllowEmptyCollection()]
        [object[]]$ArgumentList = @(),

        [Parameter(Mandatory = $true)]
        [int]$TimeoutMs
    )
    Set-StrictMode -Version Latest

    $powershell = [powershell]::Create()
    [void]$powershell.AddScript($ScriptBlock)
    foreach ($argumentValue in $ArgumentList) {
        [void]$powershell.AddArgument($argumentValue)
    }

    $asyncResult = $powershell.BeginInvoke()
    $completed = $asyncResult.AsyncWaitHandle.WaitOne($TimeoutMs)

    if (-not $completed) {
        # Stop() and Dispose() both block until the hung call returns, which is
        # exactly what this timeout exists to avoid. Request the stop and leave
        # the runspace to be collected.
        $null = $powershell.BeginStop($null, $null)
        return [pscustomobject]@{
            TimedOut      = $true
            Output        = $null
            ErrorMessages = @()
        }
    }

    $output = $null
    $errorMessages = [System.Collections.Generic.List[string]]::new()

    try {
        $output = $powershell.EndInvoke($asyncResult)
    }
    catch {
        $innerException = $_.Exception.InnerException
        $errorMessages.Add($(if ($innerException) { $innerException.Message } else { $_.Exception.Message }))
    }

    foreach ($streamError in $powershell.Streams.Error) {
        $errorMessages.Add($streamError.Exception.Message)
    }

    $powershell.Dispose()

    return [pscustomobject]@{
        TimedOut      = $false
        Output        = $output
        ErrorMessages = @($errorMessages)
    }
}

# ---------------------------------------------------------------------------
# WMI over DCOM that works on Windows PowerShell 5.1 and PowerShell 7
# (replaces Get-WmiObject / [WMIClass] / Get-Service -ComputerName, which do
# not exist in PowerShell 7; Get-CimInstance -ComputerName alone would use
# WSMan/WinRM, which ADOpsKit avoids)
# ---------------------------------------------------------------------------

function New-ADOKDcomCimSession {
    <#
    .SYNOPSIS
        Opens a CIM session to a computer over DCOM (RPC TCP 135 + dynamic
        RPC), never WSMan/WinRM.
    .DESCRIPTION
        The caller owns the session and must close it with Remove-CimSession,
        typically in a finally block. Use Get-ADOKCimInstance for a one-off
        query that opens and closes its own session.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComputerName,

        [System.Management.Automation.PSCredential]$Credential
    )
    Set-StrictMode -Version Latest

    $sessionArgs = @{
        ComputerName  = $ComputerName
        SessionOption = New-CimSessionOption -Protocol Dcom
        ErrorAction   = 'Stop'
    }
    if ($Credential) { $sessionArgs['Credential'] = $Credential }
    New-CimSession @sessionArgs
}

function Get-ADOKCimInstance {
    <#
    .SYNOPSIS
        Runs one WMI class or WQL query against a computer over DCOM and
        returns the CIM instances.
    .DESCRIPTION
        Opens a DCOM CIM session, queries, and always closes the session.
        CIM returns real types (for example LastBootUpTime and TimeGenerated
        are [datetime]), so callers must not use WMI-only methods such as
        ConvertToDateTime().
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComputerName,

        [string]$ClassName,

        [string]$Filter,

        [string]$Query,

        [string]$Namespace = 'root/cimv2',

        [System.Management.Automation.PSCredential]$Credential
    )
    Set-StrictMode -Version Latest

    if (-not $ClassName -and -not $Query) {
        throw 'Get-ADOKCimInstance requires -ClassName or -Query.'
    }

    $cimSession = $null
    try {
        $cimSession = New-ADOKDcomCimSession -ComputerName $ComputerName -Credential $Credential
        $queryArgs = @{ CimSession = $cimSession; Namespace = $Namespace; ErrorAction = 'Stop' }
        if ($Query) {
            $queryArgs['Query'] = $Query
        }
        else {
            $queryArgs['ClassName'] = $ClassName
            if ($Filter) { $queryArgs['Filter'] = $Filter }
        }
        Get-CimInstance @queryArgs
    }
    finally {
        if ($cimSession) { Remove-CimSession -CimSession $cimSession -WhatIf:$false -Confirm:$false }
    }
}

# ---------------------------------------------------------------------------
# Windows PowerShell-only modules (GroupPolicy, ADSync) on PowerShell 7
# ---------------------------------------------------------------------------

function Invoke-ADOKWindowsPowerShell {
    <#
    .SYNOPSIS
        Runs a script block that uses a Windows PowerShell-only module where
        that module's objects are intact, and returns its (flat) output.
    .DESCRIPTION
        GroupPolicy and ADSync have no native PowerShell 7 build. PowerShell 7
        loads them in the Windows PowerShell compatibility session
        ("WinPSCompatSession": a local powershell.exe child process on a
        process pipe - not WinRM) and returns deserialized objects in which
        nested properties (Gpo.Computer, GPPermission.Trustee, Som.GpoLinks,
        ADSync global settings) are only type-name strings.

        On PowerShell 7 this helper imports the module through the
        compatibility layer and runs the script block INSIDE that session, so
        it can read nested properties and must return flat values. On Windows
        PowerShell 5.1 it imports the module normally and runs the block
        in-process. Either way the block sees real module objects.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleCommands', '',
        Justification = 'Import-Module -UseWindowsPowerShell is only called inside the PSEdition -eq Core branch, i.e. on PowerShell 7, where it exists.')]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ModuleName,

        [Parameter(Mandatory = $true)]
        [scriptblock]$ScriptBlock,

        [AllowEmptyCollection()]
        [object[]]$ArgumentList = @()
    )
    Set-StrictMode -Version Latest

    if ($PSVersionTable.PSEdition -eq 'Core') {
        Import-Module -Name $ModuleName -UseWindowsPowerShell -ErrorAction Stop -WarningAction SilentlyContinue
        $compatSession = Get-PSSession -Name 'WinPSCompatSession' -ErrorAction SilentlyContinue |
            Where-Object { $_.State -eq 'Opened' } |
            Select-Object -First 1
        if (-not $compatSession) {
            throw "PowerShell 7: the Windows PowerShell compatibility session for module '$ModuleName' is not available."
        }
        # The block is rebuilt from its text inside the session (script blocks
        # do not cross a session boundary as code), after importing the module
        # there; its param() block stays first and receives $ArgumentList.
        $compatRunner = {
            param($InnerModuleName, $InnerBlockText, $InnerArgs)
            Import-Module -Name $InnerModuleName -ErrorAction Stop
            & ([scriptblock]::Create($InnerBlockText)) @InnerArgs
        }
        return Invoke-Command -Session $compatSession -ScriptBlock $compatRunner -ArgumentList $ModuleName, $ScriptBlock.ToString(), $ArgumentList
    }

    Import-Module -Name $ModuleName -ErrorAction Stop
    return & $ScriptBlock @ArgumentList
}

# ---------------------------------------------------------------------------
# SCCM / Windows Update helpers (shared by Install-ADComputerUpdate and
# Get-ADUpdateComplianceReport)
# ---------------------------------------------------------------------------

function Get-ADOKSccmEvalStateName {
    <#
    .SYNOPSIS
        Maps an SCCM/ConfigMgr CCM_SoftwareUpdate EvaluationState integer to a
        human-readable label.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [int]$StateCode
    )
    Set-StrictMode -Version Latest

    $map = @{
        0  = 'None'
        1  = 'Available'
        2  = 'Submitted'
        3  = 'Detecting'
        4  = 'PreDownload'
        5  = 'Downloading'
        6  = 'WaitInstall'
        7  = 'Installing'
        8  = 'PendingSoftReboot'
        9  = 'PendingHardReboot'
        10 = 'WaitReboot'
        11 = 'Verifying'
        12 = 'InstallComplete'
        13 = 'Error'
        14 = 'WaitServiceWindow'
        15 = 'WaitUserLogon'
        16 = 'WaitUserLogoff'
        17 = 'WaitJobUserLogon'
        18 = 'WaitUserReconnect'
        19 = 'PendingUserLogoff'
        20 = 'PendingUserLogon'
        21 = 'WaitRetry'
        22 = 'WaitPresModeOff'
        23 = 'WaitForOrchestration'
    }

    if ($map.ContainsKey($StateCode)) { return $map[$StateCode] }
    return "Unknown($StateCode)"
}

function Test-ADOKPendingReboot {
    <#
    .SYNOPSIS
        Checks whether a computer has a pending reboot via StdRegProv over an
        existing DCOM CIM session (no WinRM).
    .DESCRIPTION
        Checks the CBS RebootPending key, Windows Update RebootRequired key,
        and PendingFileRenameOperations multi-string value.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param(
        [Parameter(Mandatory = $true)]
        $CimSession
    )
    Set-StrictMode -Version Latest

    $hklm = [uint32]2147483650  # 0x80000002

    # StdRegProv reports "key or value absent" through ReturnValue. A failed
    # call or access denied (5) must not read as "no reboot pending".
    $cbs = Invoke-CimMethod -CimSession $CimSession -Namespace 'root/default' -ClassName 'StdRegProv' -MethodName 'EnumKey' -WhatIf:$false -Confirm:$false -Arguments @{
        hDefKey     = $hklm
        sSubKeyName = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
    } -ErrorAction Stop
    if ($cbs.ReturnValue -eq 5) { throw 'Access denied reading the pending-reboot registry keys (StdRegProv returned 5).' }
    if ($cbs.ReturnValue -eq 0) { return $true }

    $wu = Invoke-CimMethod -CimSession $CimSession -Namespace 'root/default' -ClassName 'StdRegProv' -MethodName 'EnumKey' -WhatIf:$false -Confirm:$false -Arguments @{
        hDefKey     = $hklm
        sSubKeyName = 'SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    } -ErrorAction Stop
    if ($wu.ReturnValue -eq 5) { throw 'Access denied reading the pending-reboot registry keys (StdRegProv returned 5).' }
    if ($wu.ReturnValue -eq 0) { return $true }

    $pfro = Invoke-CimMethod -CimSession $CimSession -Namespace 'root/default' -ClassName 'StdRegProv' -MethodName 'GetMultiStringValue' -WhatIf:$false -Confirm:$false -Arguments @{
        hDefKey     = $hklm
        sSubKeyName = 'SYSTEM\CurrentControlSet\Control\Session Manager'
        sValueName  = 'PendingFileRenameOperations'
    } -ErrorAction Stop
    if ($pfro.ReturnValue -eq 5) { throw 'Access denied reading the pending-reboot registry keys (StdRegProv returned 5).' }
    if ($pfro.ReturnValue -eq 0 -and @($pfro.sValue | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count -gt 0) {
        return $true
    }

    return $false
}

# ---------------------------------------------------------------------------
# Operational logging (all public functions)
# Log folder : $env:ADOPSKIT_LOG_PATH, default C:\Temp\Reports
# Retention  : $env:ADOPSKIT_LOG_RETENTION_DAYS, default 30 (0 keeps all)
# Files      : <FunctionName>_yyyyMMdd.log
# Writes go through .NET file APIs, so -WhatIf does not suppress them; entries
# from a dry run are marked [WhatIf]. Logging never stops the calling function.
# ---------------------------------------------------------------------------

# Contexts of the public functions currently running (innermost last).
$script:ADOKLogStack = New-Object System.Collections.ArrayList

function Get-ADOKLogFolder {
    <#
    .SYNOPSIS
        Returns the folder operational logs are written to.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    Set-StrictMode -Version Latest
    if ($env:ADOPSKIT_LOG_PATH) { return $env:ADOPSKIT_LOG_PATH }
    'C:\Temp\Reports'
}

function Start-ADOKLog {
    <#
    .SYNOPSIS
        Opens the log context for a public function and records the start entry.
    .NOTES
        Internal ADOpsKit helper. Not exported. Every call needs a matching
        Stop-ADOKLog in a finally block.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$FunctionName,

        [System.Collections.IDictionary]$BoundParameters = @{},

        [bool]$IsWhatIf = $false
    )
    Set-StrictMode -Version Latest

    $context = [pscustomobject]@{
        FunctionName = $FunctionName
        RunId        = [guid]::NewGuid().ToString('N').Substring(0, 8)
        Started      = Get-Date
        IsWhatIf     = $IsWhatIf
        Failed       = $false
        WriteWarned  = $false
    }
    [void]$script:ADOKLogStack.Add($context)

    # Secrets must never reach the log.
    $pairs = foreach ($key in @($BoundParameters.Keys)) {
        $value = $BoundParameters[$key]
        if ($key -match 'Password|Credential|Webhook|Secret' -or
            $value -is [System.Security.SecureString] -or
            $value -is [System.Management.Automation.PSCredential]) {
            "$key=***"
        }
        else {
            "$key=$(@($value) -join ',')"
        }
    }
    Write-ADOKLog -Message ("START user={0}\{1} host={2} ps={3} {4}" -f $env:USERDOMAIN, $env:USERNAME, $env:COMPUTERNAME, $PSVersionTable.PSVersion, ($pairs -join ' '))

    # Retention: only this function's own dated log files.
    $days = 30
    if ($env:ADOPSKIT_LOG_RETENTION_DAYS -match '^\d{1,4}$') { $days = [int]$env:ADOPSKIT_LOG_RETENTION_DAYS }
    if ($days -gt 0) {
        try {
            $folder = Get-ADOKLogFolder
            if ([System.IO.Directory]::Exists($folder)) {
                $cutoff = (Get-Date).AddDays(-$days)
                foreach ($file in [System.IO.Directory]::GetFiles($folder, "${FunctionName}_*.log")) {
                    if ([System.IO.File]::GetLastWriteTime($file) -lt $cutoff) { [System.IO.File]::Delete($file) }
                }
            }
        }
        catch {
            Write-Verbose "ADOpsKit log retention failed: $($_.Exception.Message)"
        }
    }
}

function Write-ADOKLog {
    <#
    .SYNOPSIS
        Appends one entry to the current function's log file. Emits nothing.
    .NOTES
        Internal ADOpsKit helper. Not exported. A no-op outside a
        Start-ADOKLog / Stop-ADOKLog pair.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Message,

        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string]$Level = 'INFO'
    )
    Set-StrictMode -Version Latest
    if ($script:ADOKLogStack.Count -eq 0) { return }
    $context = $script:ADOKLogStack[$script:ADOKLogStack.Count - 1]
    if ($Level -eq 'ERROR') { $context.Failed = $true }

    $line = '{0} [{1}] [{2}] {3}{4}{5}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $context.RunId,
        $(if ($context.IsWhatIf) { '[WhatIf] ' } else { '' }), ($Message.Trim() -replace '\r?\n', ' | '), [Environment]::NewLine

    try {
        $folder = Get-ADOKLogFolder
        [void][System.IO.Directory]::CreateDirectory($folder)
        $path = [System.IO.Path]::Combine($folder, ('{0}_{1}.log' -f $context.FunctionName, $context.Started.ToString('yyyyMMdd')))
        # Scheduled runs can overlap; retry briefly while another writer holds the file.
        for ($attempt = 1; $attempt -le 5; $attempt++) {
            try {
                [System.IO.File]::AppendAllText($path, $line, [System.Text.Encoding]::UTF8)
                break
            }
            catch [System.IO.IOException] {
                if ($attempt -eq 5) { throw }
                Start-Sleep -Milliseconds (50 * $attempt)
            }
        }
    }
    catch {
        if (-not $context.WriteWarned) {
            $context.WriteWarned = $true
            Write-Warning "ADOpsKit logging is not working: $($_.Exception.Message)"
        }
    }
}

function Write-ADOKWarning {
    <#
    .SYNOPSIS
        Write-Warning that is also recorded in the operational log.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [AllowEmptyString()]
        [string]$Message
    )
    Set-StrictMode -Version Latest
    Write-ADOKLog -Level WARN -Message $Message
    Write-Warning $Message
}

function Stop-ADOKLog {
    <#
    .SYNOPSIS
        Records the end entry and closes the current log context.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    Set-StrictMode -Version Latest
    if ($script:ADOKLogStack.Count -eq 0) { return }
    $context = $script:ADOKLogStack[$script:ADOKLogStack.Count - 1]
    $seconds = [int]((Get-Date) - $context.Started).TotalSeconds
    $outcome = if ($context.Failed) { 'END (with errors)' } else { 'END' }
    Write-ADOKLog -Message "$outcome duration=${seconds}s"
    $script:ADOKLogStack.RemoveAt($script:ADOKLogStack.Count - 1)
}

function Get-ADOKLdapDiagnosticLevel {
    <#
    .SYNOPSIS
        Returns a DC's "16 LDAP Interface Events" diagnostic level, or $null
        when it cannot be read. Event 2889 is only logged at level 2 or higher.
    .NOTES
        Internal ADOpsKit helper. Not exported.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComputerName
    )
    Set-StrictMode -Version Latest

    $session = $null
    try {
        $session = New-ADOKDcomCimSession -ComputerName $ComputerName
        $result = Invoke-CimMethod -CimSession $session -Namespace 'root/default' -ClassName 'StdRegProv' -MethodName 'GetDWORDValue' -WhatIf:$false -Confirm:$false -Arguments @{
            hDefKey     = [uint32]2147483650
            sSubKeyName = 'SYSTEM\CurrentControlSet\Services\NTDS\Diagnostics'
            sValueName  = '16 LDAP Interface Events'
        } -ErrorAction Stop
        if ($result.ReturnValue -eq 0) { return [int]$result.uValue }
        if ($result.ReturnValue -in 1, 2) { return 0 }
        return $null
    }
    catch {
        Write-Verbose "Could not read the LDAP diagnostic level on $ComputerName : $($_.Exception.Message)"
        return $null
    }
    finally {
        if ($session) { Remove-CimSession -CimSession $session -WhatIf:$false -Confirm:$false }
    }
}
