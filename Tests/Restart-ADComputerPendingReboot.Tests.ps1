Import-Module "$PSScriptRoot\..\ADOpsKit.psd1" -Force -ErrorAction Stop

BeforeAll {
    # Keep test runs out of the real C:\Temp\Reports.
    $env:ADOPSKIT_LOG_PATH = Join-Path $TestDrive 'logs'
}

Describe "Restart-ADComputerPendingReboot" {

    Context "Function shape and parameter defaults" {

        It "Should support CmdletBinding, -WhatIf, and -Confirm" {
            $cmd = Get-Command Restart-ADComputerPendingReboot
            $cmd.CmdletBinding | Should -BeTrue
            $cmd.Parameters.ContainsKey('WhatIf') | Should -BeTrue
            $cmd.Parameters.ContainsKey('Confirm') | Should -BeTrue
        }

        It "Should default OutputFolder to C:\Temp\Reports\Restart-ADComputerPendingReboot" {
            $ast   = (Get-Command Restart-ADComputerPendingReboot).ScriptBlock.Ast
            $param = $ast.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'OutputFolder' }
            $param.DefaultValue.ToString() | Should -Match 'C:\\Temp\\Reports\\Restart-ADComputerPendingReboot'
        }

        It "Should default MaxWaitMinutes to 10 and PollIntervalSeconds to 15" {
            $ast = (Get-Command Restart-ADComputerPendingReboot).ScriptBlock.Ast
            ($ast.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'MaxWaitMinutes' }).DefaultValue.ToString() | Should -Be '10'
            ($ast.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'PollIntervalSeconds' }).DefaultValue.ToString() | Should -Be '15'
        }
    }

    Context "Execution with mocked AD and DCOM CIM (runs in CI, no domain needed)" {

        BeforeAll {
            if (-not (Get-Command Get-ADComputer -ErrorAction SilentlyContinue)) {
                function global:Get-ADComputer {
                    param([string]$SearchBase, [string]$Filter, [string[]]$Properties)
                }
            }
        }

        It "Writes an error and stops when no computers are found in the OU" {
            Mock -ModuleName ADOpsKit Import-Module { } -ParameterFilter { $Name -eq 'ActiveDirectory' }
            Mock -ModuleName ADOpsKit Get-ADComputer { }
            Mock -ModuleName ADOpsKit Write-Host { }

            $err = $null
            $outDir = Join-Path $TestDrive 'empty-reboot'
            Restart-ADComputerPendingReboot -SearchBase 'OU=Empty,DC=contoso,DC=com' -OutputFolder $outDir -Confirm:$false -ErrorVariable err -ErrorAction SilentlyContinue

            ($err | Select-Object -First 1).Exception.Message | Should -Match 'No computers were found'
            $outDir | Should -Not -Exist
        }

        It "Skips clean/offline hosts, reboots pending host, waits for newer LastBootUpTime, and verifies services" {
            $script:bootCallCount = @{}

            Mock -ModuleName ADOpsKit Test-ADOKTcpPort { $ComputerName -ne 'SRV-OFFLINE.contoso.com' }
            Mock -ModuleName ADOpsKit New-ADOKDcomCimSession {
                New-CimSession -ComputerName $ComputerName -SessionOption (New-CimSessionOption -Protocol Dcom) -SkipTestConnection
            }
            Mock -ModuleName ADOpsKit Remove-CimSession { }
            Mock -ModuleName ADOpsKit Test-ADOKPendingReboot { $CimSession.ComputerName -eq 'SRV-PENDING.contoso.com' }
            Mock -ModuleName ADOpsKit Start-Sleep { }
            Mock -ModuleName ADOpsKit Write-Host { }

            Mock -ModuleName ADOpsKit Get-CimInstance {
                if ($ClassName -eq 'CCM_SoftwareUpdate') { return @() }
                if ($ClassName -eq 'Win32_OperatingSystem') {
                    $name = $CimSession.ComputerName
                    if (-not $script:bootCallCount.ContainsKey($name)) { $script:bootCallCount[$name] = 0 }
                    $script:bootCallCount[$name]++
                    $boot = if ($script:bootCallCount[$name] -eq 1) {
                        [datetime]'2026-12-18T10:00:00'
                    }
                    else {
                        [datetime]'2026-12-19T22:00:00'
                    }
                    return New-CimInstance -ClassName 'Win32_OperatingSystem' -ClientOnly -Property @{
                        CSName         = $name
                        LastBootUpTime = $boot
                    }
                }
                if ($ClassName -eq 'Win32_Service') {
                    return [pscustomobject]@{ Name = 'W32Time'; State = 'Running' }
                }
            }

            Mock -ModuleName ADOpsKit Invoke-CimMethod { [pscustomobject]@{ ReturnValue = 0 } }

            $outDir = Join-Path $TestDrive 'rolling-ok'
            $res = @(Restart-ADComputerPendingReboot `
                -ComputerName 'SRV-CLEAN.contoso.com', 'SRV-OFFLINE.contoso.com', 'SRV-PENDING.contoso.com' `
                -VerifyService 'W32Time' `
                -OutputFolder $outDir `
                -Confirm:$false)

            $res.Count | Should -Be 3
            ($res | Where-Object ComputerName -eq 'SRV-CLEAN.contoso.com').Status | Should -Be 'NoRebootPending'
            ($res | Where-Object ComputerName -eq 'SRV-OFFLINE.contoso.com').Status | Should -Be 'Offline'
            $pending = $res | Where-Object ComputerName -eq 'SRV-PENDING.contoso.com'
            $pending.Status | Should -Be 'RebootedOK'
            $pending.ServiceStatus | Should -Be 'W32Time=Running'
            Should -Invoke -ModuleName ADOpsKit Invoke-CimMethod -Times 1 -ParameterFilter { $MethodName -eq 'Reboot' }
            Get-ChildItem -LiteralPath $outDir -Filter '*_PendingReboot.csv' | Should -Not -BeNullOrEmpty
        }

        It "Does not call Reboot or write CSV under -WhatIf" {
            Mock -ModuleName ADOpsKit Test-ADOKTcpPort { $true }
            Mock -ModuleName ADOpsKit New-ADOKDcomCimSession {
                New-CimSession -ComputerName $ComputerName -SessionOption (New-CimSessionOption -Protocol Dcom) -SkipTestConnection
            }
            Mock -ModuleName ADOpsKit Remove-CimSession { }
            Mock -ModuleName ADOpsKit Test-ADOKPendingReboot { $true }
            Mock -ModuleName ADOpsKit Write-Host { }
            Mock -ModuleName ADOpsKit Get-CimInstance {
                if ($ClassName -eq 'CCM_SoftwareUpdate') { return @() }
                if ($ClassName -eq 'Win32_OperatingSystem') {
                    return New-CimInstance -ClassName 'Win32_OperatingSystem' -ClientOnly -Property @{
                        CSName         = $CimSession.ComputerName
                        LastBootUpTime = [datetime]'2026-12-18T10:00:00'
                    }
                }
            }
            Mock -ModuleName ADOpsKit Invoke-CimMethod { [pscustomobject]@{ ReturnValue = 0 } }

            $outDir = Join-Path $TestDrive 'whatif-reboot'
            $res = @(Restart-ADComputerPendingReboot -ComputerName 'SRV01.contoso.com' -OutputFolder $outDir -WhatIf)

            $res[0].Status | Should -Be 'WhatIf'
            Should -Invoke -ModuleName ADOpsKit Invoke-CimMethod -Times 0 -ParameterFilter { $MethodName -eq 'Reboot' }
            $outDir | Should -Not -Exist
        }

        It "Halts rolling reboot immediately after a verified service fails to start" {
            $script:bootCallCount = @{}

            Mock -ModuleName ADOpsKit Test-ADOKTcpPort { $true }
            Mock -ModuleName ADOpsKit New-ADOKDcomCimSession {
                New-CimSession -ComputerName $ComputerName -SessionOption (New-CimSessionOption -Protocol Dcom) -SkipTestConnection
            }
            Mock -ModuleName ADOpsKit Remove-CimSession { }
            Mock -ModuleName ADOpsKit Test-ADOKPendingReboot { $true }
            Mock -ModuleName ADOpsKit Start-Sleep { }
            Mock -ModuleName ADOpsKit Write-Host { }
            Mock -ModuleName ADOpsKit Write-Warning { }
            Mock -ModuleName ADOpsKit Get-CimInstance {
                if ($ClassName -eq 'CCM_SoftwareUpdate') { return @() }
                if ($ClassName -eq 'Win32_OperatingSystem') {
                    $name = $CimSession.ComputerName
                    if (-not $script:bootCallCount.ContainsKey($name)) { $script:bootCallCount[$name] = 0 }
                    $script:bootCallCount[$name]++
                    $boot = if ($script:bootCallCount[$name] -eq 1) {
                        [datetime]'2026-12-18T10:00:00'
                    }
                    else {
                        [datetime]'2026-12-19T22:00:00'
                    }
                    return New-CimInstance -ClassName 'Win32_OperatingSystem' -ClientOnly -Property @{
                        CSName         = $name
                        LastBootUpTime = $boot
                    }
                }
                if ($ClassName -eq 'Win32_Service') {
                    return [pscustomobject]@{ Name = 'CcmExec'; State = 'Stopped' }
                }
            }
            Mock -ModuleName ADOpsKit Invoke-CimMethod { [pscustomobject]@{ ReturnValue = 0 } }

            $outDir = Join-Path $TestDrive 'halt-reboot'
            $res = @(Restart-ADComputerPendingReboot `
                -ComputerName 'SRV-FIRST.contoso.com', 'SRV-SECOND.contoso.com' `
                -VerifyService 'CcmExec' `
                -OutputFolder $outDir `
                -Confirm:$false)

            # Should halt after SRV-FIRST and never reboot SRV-SECOND
            $res.Count | Should -Be 1
            $res[0].ComputerName | Should -Be 'SRV-FIRST.contoso.com'
            $res[0].Status | Should -Be 'RecoveredWithServiceIssues'
            Should -Invoke -ModuleName ADOpsKit Invoke-CimMethod -Times 1 -ParameterFilter { $MethodName -eq 'Reboot' }
        }
    }
}

Describe 'Restart-ADComputerPendingReboot under -WhatIf' {
    BeforeAll {
        if (-not (Get-Command Get-ADComputer -ErrorAction SilentlyContinue)) {
            function global:Get-ADComputer { param([string]$SearchBase, [string]$Filter, [string[]]$Properties) }
        }
    }

    It 'reports a pending reboot without restarting' {
        Mock -ModuleName ADOpsKit Import-Module { } -ParameterFilter { $Name -eq 'ActiveDirectory' }
        Mock -ModuleName ADOpsKit Get-ADComputer { [pscustomobject]@{ Name = 'SRV01'; DNSHostName = 'SRV01.contoso.com'; Enabled = $true } }
        Mock -ModuleName ADOpsKit Test-ADOKTcpPort { $true }
        Mock -ModuleName ADOpsKit New-ADOKDcomCimSession {
            New-CimSession -ComputerName $ComputerName -SessionOption (New-CimSessionOption -Protocol Dcom) -SkipTestConnection
        }
        Mock -ModuleName ADOpsKit Remove-CimSession { }
        Mock -ModuleName ADOpsKit Test-ADOKPendingReboot { $true }
        Mock -ModuleName ADOpsKit Get-CimInstance {
            if ($ClassName -eq 'Win32_OperatingSystem') {
                New-CimInstance -ClassName 'Win32_OperatingSystem' -ClientOnly -Property @{ CSName = 'SRV01'; LastBootUpTime = [datetime]'2026-12-18T10:00:00' }
            }
        }
        Mock -ModuleName ADOpsKit Write-Host { }
        Mock -ModuleName ADOpsKit Invoke-CimMethod { [pscustomobject]@{ ReturnValue = 0 } }

        $result = Restart-ADComputerPendingReboot -SearchBase 'OU=Servers,DC=contoso,DC=com' -OutputFolder (Join-Path $TestDrive 'whatif') -WhatIf
        $result.PendingSource | Should -Not -Be 'None'
        $result.RebootAction | Should -Not -Be 'Rebooted'
        Should -Invoke -ModuleName ADOpsKit Invoke-CimMethod -Times 0 -Exactly
    }
}
