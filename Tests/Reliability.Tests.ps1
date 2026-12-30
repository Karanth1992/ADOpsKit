Import-Module "$PSScriptRoot\..\ADOpsKit.psd1" -Force -ErrorAction Stop

BeforeAll {
    # Keep test runs out of the real C:\Temp\Reports.
    $env:ADOPSKIT_LOG_PATH = Join-Path $TestDrive 'logs'

    # CI runners have no RSAT; stubs let Pester mock these commands there.
    foreach ($name in 'Get-ADDomainController', 'Get-ADDomain', 'Get-ADForest', 'Get-ADComputer',
        'Get-ADReplicationPartnerMetadata', 'Get-ADReplicationQueueOperation', 'Get-ADReplicationFailure',
        'Get-ADReplicationSubnet', 'Get-ADReplicationSiteLink', 'Get-ADTrust') {
        if (-not (Get-Command $name -ErrorAction SilentlyContinue)) {
            Set-Item -Path "function:global:$name" -Value { param($Filter, $Identity, $Target, $Server, $Properties, $SearchBase, $Credential) }
        }
    }

    function Get-SourceFunction {
        # Returns the source of a function nested inside a module file.
        param([string]$File, [string]$Name)
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path "$PSScriptRoot\..\Public" $File), [ref]$null, [ref]$null)
        $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name }, $true).Extent.Text
    }
}

Describe 'Invoke-ADOKWithTimeout' {
    It 'returns at the timeout even when the call cannot be interrupted' {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $result = InModuleScope ADOpsKit {
            Invoke-ADOKWithTimeout -TimeoutMs 500 -ScriptBlock { [System.Threading.Thread]::Sleep(8000) }
        }
        $result.TimedOut | Should -BeTrue
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 5
    }
}

Describe 'Test-ADOKPendingReboot' {
    BeforeEach { Mock -ModuleName ADOpsKit Write-Host { } }

    It 'throws instead of answering false when access is denied' {
        Mock -ModuleName ADOpsKit Invoke-CimMethod -RemoveParameterType CimSession { [pscustomobject]@{ ReturnValue = 5 } }
        { InModuleScope ADOpsKit { Test-ADOKPendingReboot -CimSession 'fake' } } | Should -Throw '*Access denied*'
    }

    It 'throws when the remote call fails' {
        Mock -ModuleName ADOpsKit Invoke-CimMethod -RemoveParameterType CimSession { throw 'RPC server unavailable' }
        { InModuleScope ADOpsKit { Test-ADOKPendingReboot -CimSession 'fake' } } | Should -Throw '*RPC server*'
    }

    It 'returns false when the keys are absent' {
        Mock -ModuleName ADOpsKit Invoke-CimMethod -RemoveParameterType CimSession { [pscustomobject]@{ ReturnValue = 2 } }
        InModuleScope ADOpsKit { Test-ADOKPendingReboot -CimSession 'fake' } | Should -BeFalse
    }
}

Describe 'Get-ADForestHealth colouring' {
    BeforeAll {
        Invoke-Expression (Get-SourceFunction 'Get-ADForestHealth.ps1' 'New-MetricCell')
        Invoke-Expression (Get-SourceFunction 'Get-ADForestHealth.ps1' 'New-StatusCell')
        function ConvertTo-ADOKXmlEscaped { param($Value) $Value }
    }

    It 'shows <Free> GB free as <Colour>' -TestCases @(
        @{ Free = 5.0;   Colour = '#D9534F' }
        @{ Free = 30.0;  Colour = '#FFD966' }
        @{ Free = 200.0; Colour = '#6BBF59' }
    ) {
        New-MetricCell $Free -WarnThreshold 40 -DangerThreshold 20 -LowerIsWorse | Should -Match $Colour
    }

    It 'keeps high CPU red' {
        New-MetricCell 95.0 -WarnThreshold 75 -DangerThreshold 90 | Should -Match '#D9534F'
    }

    It 'marks a missing result Unknown' {
        New-MetricCell $null -WarnThreshold 75 -DangerThreshold 90 | Should -Match '>Unknown<'
        New-StatusCell '' | Should -Match '>Unknown<'
    }
}

Describe 'Test-ADDCDiagHealth alerting' {
    BeforeEach {
        Mock -ModuleName ADOpsKit Write-Host { }
        Mock -ModuleName ADOpsKit Start-Sleep { }
        Mock -ModuleName ADOpsKit Get-ADDomain { [pscustomobject]@{ DNSRoot = 'contoso.com' } }
        $script:run = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:common = @{
            DomainController = 'DC01.test.local'
            StateFilePath    = Join-Path $script:run 'state.json'
            AlertLogPath     = Join-Path $script:run 'alerts.csv'
            WarningAction    = 'SilentlyContinue'
        }
    }

    It 'alerts when the health check itself fails' {
        Mock -ModuleName ADOpsKit Test-Connection { throw 'boom' }
        $result = Test-ADDCDiagHealth @common
        $result.Status | Should -Be 'Unknown'
        $result.Alerted | Should -BeTrue
    }

    It 'raises the alert again when the email could not be sent' {
        Mock -ModuleName ADOpsKit Test-Connection { $false }
        Mock -ModuleName ADOpsKit Send-MailMessage { throw 'SMTP down' }
        $mail = @{ SmtpServer = 'smtp.contoso.com'; From = 'a@contoso.com'; To = 'b@contoso.com' }
        (Test-ADDCDiagHealth @common @mail).Alerted | Should -BeTrue
        (Test-ADDCDiagHealth @common @mail).Alerted | Should -BeTrue
    }
}

Describe 'Get-InsecureLDAPBinds coverage' {
    BeforeEach {
        Mock -ModuleName ADOpsKit Write-Host { }
        Mock -ModuleName ADOpsKit Get-ADDomainController { [pscustomobject]@{ HostName = 'DC01.test.local' } }
    }

    It 'reports an error, not "none found", when no DC could be queried' {
        Mock -ModuleName ADOpsKit Test-Connection { $false }
        $err = $null
        Get-InsecureLDAPBinds -OutputPath (Join-Path $TestDrive 'ldap') -ErrorVariable err -ErrorAction SilentlyContinue -WarningAction SilentlyContinue
        "$($err | Select-Object -First 1)" | Should -Match 'UNKNOWN'
        Should -Invoke -ModuleName ADOpsKit Write-Host -Times 0 -ParameterFilter { "$Object" -match 'No insecure LDAP binds' }
    }

    It 'warns when a DC does not log event 2889' {
        Mock -ModuleName ADOpsKit Test-Connection { $true }
        Mock -ModuleName ADOpsKit Test-ADOKTcpPort { $true }
        Mock -ModuleName ADOpsKit Get-ADOKLdapDiagnosticLevel { 0 }
        Mock -ModuleName ADOpsKit Get-ADOKCimInstance { }
        $warnings = $null
        Get-InsecureLDAPBinds -OutputPath (Join-Path $TestDrive 'ldap') -WarningVariable warnings -WarningAction SilentlyContinue
        "$warnings" | Should -Match 'incomplete'
        Should -Invoke -ModuleName ADOpsKit Write-Host -Times 0 -ParameterFilter { "$Object" -match 'No insecure LDAP binds' }
    }
}

Describe 'Get-DCDecommissionReadiness with every query failing' {
    It 'still writes a report and marks the sections UNKNOWN' {
        Mock -ModuleName ADOpsKit Import-Module { } -ParameterFilter { $Name -eq 'ActiveDirectory' }
        Mock -ModuleName ADOpsKit Write-Host { }
        Mock -ModuleName ADOpsKit Test-Connection { $true }
        Mock -ModuleName ADOpsKit Test-Path { Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath }
        Mock -ModuleName ADOpsKit Test-Path { $false } -ParameterFilter { "$LiteralPath" -like '\\*' }
        Mock -ModuleName ADOpsKit New-ADOKDcomCimSession { throw 'access denied' }
        Mock -ModuleName ADOpsKit Get-WinEvent { throw 'access denied' }
        foreach ($command in 'Get-ADDomainController', 'Get-ADDomain', 'Get-ADForest', 'Get-ADReplicationPartnerMetadata',
            'Get-ADReplicationSubnet', 'Get-ADReplicationSiteLink', 'Get-ADTrust') {
            Mock -ModuleName ADOpsKit $command { throw 'access denied' }
        }
        $out = Join-Path $TestDrive 'decomm'
        $result = Get-DCDecommissionReadiness -DCName 'DC01.invalid' -OutputPath $out -WarningAction SilentlyContinue
        $result.DFSREvents.QueryFailed | Should -BeTrue
        $report = Get-ChildItem -LiteralPath $out -Filter '*.html'
        $report | Should -Not -BeNullOrEmpty
        $html = Get-Content -LiteralPath $report.FullName -Raw
        $html | Should -Match 'UNKNOWN - query failed'
        $html | Should -Not -Match 'OK\s+.{1,3}\s*No roles held'
    }
}

Describe 'Reboot safety' {
    BeforeEach {
        Mock -ModuleName ADOpsKit Write-Host { }
        Mock -ModuleName ADOpsKit Test-ADOKTcpPort { $true }
        Mock -ModuleName ADOpsKit New-ADOKDcomCimSession {
            New-CimSession -ComputerName $ComputerName -SessionOption (New-CimSessionOption -Protocol Dcom) -SkipTestConnection
        }
        Mock -ModuleName ADOpsKit Remove-CimSession { }
    }

    It 'does not reboot a host while the install it just triggered is running' {
        Mock -ModuleName ADOpsKit Import-Module { } -ParameterFilter { $Name -eq 'ActiveDirectory' }
        Mock -ModuleName ADOpsKit Get-ADComputer { [pscustomobject]@{ Name = 'SRV01'; DNSHostName = 'SRV01.contoso.com' } }
        Mock -ModuleName ADOpsKit Test-ADOKPendingReboot { $true }
        Mock -ModuleName ADOpsKit Get-CimInstance {
            if ($ClassName -eq 'CCM_SoftwareUpdate') {
                return New-CimInstance -ClassName 'CCM_SoftwareUpdate' -Namespace 'root/ccm/ClientSDK' -ClientOnly -Property @{
                    ArticleID = '5050009'; EvaluationState = [uint32]1; ComplianceState = [uint32]0
                }
            }
        }
        Mock -ModuleName ADOpsKit Invoke-CimMethod { [pscustomobject]@{ ReturnValue = 0 } }

        $result = Install-ADComputerUpdate -SearchBase 'OU=Servers,DC=contoso,DC=com' -KBId 'KB5050009' `
            -OutputFolder (Join-Path $TestDrive 'i') -AllowReboot -Confirm:$false -WarningAction SilentlyContinue
        $result.Status | Should -Be 'InstallTriggered'
        $result.RebootAction | Should -Match 'Deferred'
        Should -Invoke -ModuleName ADOpsKit Invoke-CimMethod -Times 0 -ParameterFilter { $MethodName -eq 'Reboot' }
    }

    It 'does not claim "no reboot pending" in the compliance report when the check fails' {
        Mock -ModuleName ADOpsKit Import-Module { } -ParameterFilter { $Name -eq 'ActiveDirectory' }
        Mock -ModuleName ADOpsKit Get-ADComputer { [pscustomobject]@{ Name = 'SRV01'; DNSHostName = 'SRV01.contoso.com' } }
        Mock -ModuleName ADOpsKit Test-ADOKPendingReboot { throw 'access denied' }
        Mock -ModuleName ADOpsKit Get-CimInstance {
            if ($ClassName -eq 'Win32_QuickFixEngineering') { [pscustomobject]@{ HotFixID = 'KB5050009' } }
        }
        $result = Get-ADUpdateComplianceReport -SearchBase 'OU=Servers,DC=contoso,DC=com' -KBId 'KB5050009' `
            -OutputFolder (Join-Path $TestDrive 'c') -WarningAction SilentlyContinue
        $result.PendingReboot | Should -Be 'Unknown'
        $result.Notes | Should -Match 'could not be checked'
    }

    It 'reports Unknown, not NoRebootPending, when the reboot check fails' {
        Mock -ModuleName ADOpsKit Test-ADOKPendingReboot { throw 'access denied' }
        Mock -ModuleName ADOpsKit Get-CimInstance { }
        $result = Restart-ADComputerPendingReboot -ComputerName 'SRV01.contoso.com' -OutputFolder (Join-Path $TestDrive 'r') `
            -Confirm:$false -WarningAction SilentlyContinue
        $result.Status | Should -Be 'Unknown'
    }
}

Describe 'Generated scheduled task script' {
    BeforeAll {
        function Write-ADOKLog { param($Message, $Level) }
        Invoke-Expression (Get-SourceFunction 'Register-ADOpsKitScheduledTasks.ps1' 'ConvertTo-EscapedLiteral')
        Invoke-Expression (Get-SourceFunction 'Register-ADOpsKitScheduledTasks.ps1' 'New-ADOpsKitTask')
        Mock Get-ScheduledTask { }
        Mock Register-ScheduledTask -RemoveParameterType Action, Trigger, Settings, Principal { }
        Mock Write-Host { }

        function Invoke-GeneratedTask {
            param([string]$Command)
            $base = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            New-ADOpsKitTask -TaskName 'T' -Description 'd' -ScriptBlock $Command -Account 'CONTOSO\svc$' -IsGmsa -BasePath $base -ScriptsPath (Join-Path $base 'Scripts') -Trigger (New-ScheduledTaskTrigger -Daily -At '06:00')
            $file = Join-Path $base 'Scripts\T.ps1'
            Get-Content -LiteralPath $file -Raw | Should -Match "Import-Module 'ADOpsKit'"
            (Get-Content -LiteralPath $file -Raw).Replace("Import-Module 'ADOpsKit' -ErrorAction Stop", '') |
                Set-Content -LiteralPath $file
            $null = powershell.exe -NoProfile -ExecutionPolicy Bypass -File $file
            $LASTEXITCODE
        }
    }

    It 'exits 1 when the function reports a non-terminating error' {
        Invoke-GeneratedTask "Write-Error 'query failed'" | Should -Be 1
    }

    It 'exits 0 on success' {
        Invoke-GeneratedTask "'done'" | Should -Be 0
    }
}

Describe 'Test-DCPortHealth UDP ports' {
    It 'marks 137 and 138 NotTested' {
        Mock -ModuleName ADOpsKit Write-Host { }
        Mock -ModuleName ADOpsKit Get-ADDomainController { [pscustomobject]@{ HostName = 'DC01.test.local'; Site = 'A' } }
        Mock -ModuleName ADOpsKit Test-ADOKTcpPort { $true }
        $csv = Join-Path $TestDrive 'ports.csv'
        Test-DCPortHealth -ExportPath $csv
        $rows = @(Import-Csv -LiteralPath $csv | Where-Object Status -eq 'NotTested')
        ($rows.Port | Sort-Object) -join ',' | Should -Be '137,138'
    }
}

Describe 'dcdiag event-log tests that could not run' {
    BeforeAll {
        Invoke-Expression (Get-SourceFunction 'Test-ADDCDiagHealth.ps1' 'ConvertFrom-ADOKDcDiagOutput')
    }

    It 'are not reported as failed' {
        # Shape of real dcdiag output when remote event log access is blocked.
        $parsed = ConvertFrom-ADOKDcDiagOutput -Lines @(
            '      Starting test: KccEvent'
            '         The event log Directory Service on server DC01.contoso.com could not'
            '         be queried, error 0x6ba "The RPC server is unavailable."'
            '         ......................... DC01 failed test KccEvent'
            '      Starting test: Replications'
            '         ......................... DC01 failed test Replications'
        )
        $parsed['KccEvent'] | Should -Be 'CouldNotRun'
        $parsed['Replications'] | Should -Be 'Failed'
    }
}

Describe 'Get-DCDecommissionReadiness logon activity' {
    It 'reads each event type separately and says which one hit the limit' {
        Mock -ModuleName ADOpsKit Import-Module { } -ParameterFilter { $Name -eq 'ActiveDirectory' }
        Mock -ModuleName ADOpsKit Write-Host { }
        Mock -ModuleName ADOpsKit Test-Connection { $true }
        Mock -ModuleName ADOpsKit Test-Path { Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath }
        Mock -ModuleName ADOpsKit Test-Path { $false } -ParameterFilter { "$LiteralPath" -like '\\*' }
        Mock -ModuleName ADOpsKit New-ADOKDcomCimSession { throw 'not under test' }
        foreach ($command in 'Get-ADDomainController', 'Get-ADDomain', 'Get-ADForest', 'Get-ADReplicationPartnerMetadata',
            'Get-ADReplicationSubnet', 'Get-ADReplicationSiteLink', 'Get-ADTrust') {
            Mock -ModuleName ADOpsKit $command { throw 'not under test' }
        }
        Mock -ModuleName ADOpsKit Get-WinEvent {
            $id = [int]@($FilterHashtable.Id)[0]
            $count = @{ 4624 = 1000; 4776 = 3 }[$id]
            foreach ($i in 1..[int]$count) {
                if ($count) { [pscustomobject]@{ Id = $id; TimeCreated = (Get-Date).AddMinutes(-$i); Message = 'x' } }
            }
        }
        $result = Get-DCDecommissionReadiness -DCName 'DC01.invalid' -OutputPath (Join-Path $TestDrive 'logons') -WarningAction SilentlyContinue
        $ntlm = $result.LogonActivity | Where-Object EventId -eq '4776'
        $logons = $result.LogonActivity | Where-Object EventId -eq '4624'
        $ntlm.Count | Should -Be 3
        $logons.Count | Should -Be 1000
        $logons.CoversSince | Should -Not -Be $ntlm.CoversSince
    }
}

Describe 'Read-only CIM calls under -WhatIf' {
    It 'are not skipped by the registry checks' {
        $helpers = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\Private\Helpers.ps1')
        $calls = @($helpers | Where-Object { $_ -match "Invoke-CimMethod .*StdRegProv" })
        $calls.Count | Should -BeGreaterThan 0
        @($calls | Where-Object { $_ -notmatch '-WhatIf:\$false' }).Count | Should -Be 0
    }
}

Describe 'dcdiag permission failures' {
    BeforeAll {
        Invoke-Expression (Get-SourceFunction 'Test-ADDCDiagHealth.ps1' 'ConvertFrom-ADOKDcDiagOutput')
    }

    It 'are reported as not run' {
        # Lines dcdiag printed when run as a member server's SYSTEM account.
        $parsed = ConvertFrom-ADOKDcDiagOutput -Lines @(
            '      Starting test: NetLogons'
            '         [DC01] User credentials does not have permission to perform this'
            '         operation.'
            '         ......................... DC01 failed test NetLogons'
            '      Starting test: Replications'
            '         [Replications Check,DC01] DsReplicaGetInfo(PENDING_OPS, NULL) failed,'
            ''
            '         error 0x2105 "Replication access was denied."'
            '         ......................... DC01 failed test Replications'
            '      Starting test: Services'
            '         Could not open Service Control Manager on DC01.contoso.com, error 0x5'
            '         "Access is denied."'
            '         ......................... DC01 failed test Services'
        )
        @($parsed.Values | Where-Object { $_ -eq 'CouldNotRun' }).Count | Should -Be 3
    }
}
