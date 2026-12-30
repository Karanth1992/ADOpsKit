Import-Module "$PSScriptRoot\..\ADOpsKit.psd1" -Force -ErrorAction Stop

BeforeAll {
    # Keep test runs out of the real C:\Temp\Reports.
    $env:ADOPSKIT_LOG_PATH = Join-Path $TestDrive 'logs'
}

Describe "Install-ADComputerUpdate" {

    Context "Function shape and parameter defaults" {

        It "Should support CmdletBinding and -WhatIf (SupportsShouldProcess)" {
            $cmd = Get-Command Install-ADComputerUpdate
            $cmd.CmdletBinding | Should -BeTrue
            $cmd.Parameters.ContainsKey('WhatIf') | Should -BeTrue
            $cmd.Parameters.ContainsKey('Confirm') | Should -BeTrue
        }

        It "Should default OutputFolder to C:\Temp\Reports\Install-ADComputerUpdate" {
            $ast   = (Get-Command Install-ADComputerUpdate).ScriptBlock.Ast
            $param = $ast.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'OutputFolder' }
            $param.DefaultValue.ToString() | Should -Match 'C:\\Temp\\Reports\\Install-ADComputerUpdate'
        }

        It "Should default TimeoutSeconds to 3" {
            $ast   = (Get-Command Install-ADComputerUpdate).ScriptBlock.Ast
            $param = $ast.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'TimeoutSeconds' }
            $param.DefaultValue.ToString() | Should -Be '3'
        }

        It "Should reject an invalid KBId format" {
            { Install-ADComputerUpdate -SearchBase 'OU=Servers,DC=contoso,DC=com' -KBId 'NOT-A-KB' } |
                Should -Throw '*Invalid KBId*'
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
            $outDir = Join-Path $TestDrive 'empty-ou'
            Install-ADComputerUpdate -SearchBase 'OU=Empty,DC=contoso,DC=com' -KBId 'KB5050009' -OutputFolder $outDir -Confirm:$false -ErrorVariable err -ErrorAction SilentlyContinue

            ($err | Select-Object -First 1).Exception.Message | Should -Match 'No computers were found'
            $outDir | Should -Not -Exist
        }

        It "Triggers InstallUpdates for missing SCCM update, skips already installed and offline, and does not auto-reboot" {
            Mock -ModuleName ADOpsKit Import-Module { } -ParameterFilter { $Name -eq 'ActiveDirectory' }
            Mock -ModuleName ADOpsKit Get-ADComputer {
                @(
                    [pscustomobject]@{ Name = 'SRV-MISSING'; DNSHostName = 'SRV-MISSING.contoso.com'; Enabled = $true },
                    [pscustomobject]@{ Name = 'SRV-DONE';    DNSHostName = 'SRV-DONE.contoso.com';    Enabled = $true },
                    [pscustomobject]@{ Name = 'SRV-OFFLINE'; DNSHostName = 'SRV-OFFLINE.contoso.com'; Enabled = $true }
                )
            }
            Mock -ModuleName ADOpsKit Test-ADOKTcpPort { $ComputerName -ne 'SRV-OFFLINE.contoso.com' }
            Mock -ModuleName ADOpsKit New-ADOKDcomCimSession {
                New-CimSession -ComputerName $ComputerName -SessionOption (New-CimSessionOption -Protocol Dcom) -SkipTestConnection
            }
            Mock -ModuleName ADOpsKit Remove-CimSession { }
            Mock -ModuleName ADOpsKit Test-ADOKPendingReboot { $false }
            Mock -ModuleName ADOpsKit Write-Host { }

            Mock -ModuleName ADOpsKit Get-CimInstance {
                if ($ClassName -eq 'Win32_QuickFixEngineering') {
                    if ($CimSession.ComputerName -eq 'SRV-DONE.contoso.com') {
                        return [pscustomobject]@{ HotFixID = 'KB5050009' }
                    }
                    return @()
                }
                if ($ClassName -eq 'CCM_SoftwareUpdate') {
                    if ($CimSession.ComputerName -eq 'SRV-MISSING.contoso.com') {
                        return New-CimInstance -ClassName 'CCM_SoftwareUpdate' -Namespace 'root/ccm/ClientSDK' -ClientOnly -Property @{
                            ArticleID       = '5050009'
                            EvaluationState = [uint32]1
                            ComplianceState = [uint32]0
                        }
                    }
                    return @()
                }
            }

            Mock -ModuleName ADOpsKit Invoke-CimMethod {
                [pscustomobject]@{ ReturnValue = 0 }
            }

            $outDir = Join-Path $TestDrive 'install-logs'
            $res = @(Install-ADComputerUpdate -SearchBase 'OU=Servers,DC=contoso,DC=com' -KBId '5050009' -OutputFolder $outDir -Confirm:$false)

            $res.Count | Should -Be 3
            ($res | Where-Object ComputerName -eq 'SRV-MISSING.contoso.com').Status | Should -Be 'InstallTriggered'
            ($res | Where-Object ComputerName -eq 'SRV-DONE.contoso.com').Status | Should -Be 'AlreadyInstalled'
            ($res | Where-Object ComputerName -eq 'SRV-OFFLINE.contoso.com').Status | Should -Be 'Offline'
            Should -Invoke -ModuleName ADOpsKit Invoke-CimMethod -Times 1 -ParameterFilter { $MethodName -eq 'InstallUpdates' }
            Should -Invoke -ModuleName ADOpsKit Invoke-CimMethod -Times 0 -ParameterFilter { $MethodName -eq 'Reboot' }
            Get-ChildItem -LiteralPath $outDir -Filter '*_InstallUpdate_KB5050009.csv' | Should -Not -BeNullOrEmpty
        }

        It "Does not call InstallUpdates or write CSV under -WhatIf" {
            Mock -ModuleName ADOpsKit Import-Module { } -ParameterFilter { $Name -eq 'ActiveDirectory' }
            Mock -ModuleName ADOpsKit Get-ADComputer {
                [pscustomobject]@{ Name = 'SRV01'; DNSHostName = 'SRV01.contoso.com'; Enabled = $true }
            }
            Mock -ModuleName ADOpsKit Test-ADOKTcpPort { $true }
            Mock -ModuleName ADOpsKit New-ADOKDcomCimSession {
                New-CimSession -ComputerName $ComputerName -SessionOption (New-CimSessionOption -Protocol Dcom) -SkipTestConnection
            }
            Mock -ModuleName ADOpsKit Remove-CimSession { }
            Mock -ModuleName ADOpsKit Test-ADOKPendingReboot { $true }
            Mock -ModuleName ADOpsKit Write-Host { }
            Mock -ModuleName ADOpsKit Get-CimInstance {
                if ($ClassName -eq 'CCM_SoftwareUpdate') {
                    return New-CimInstance -ClassName 'CCM_SoftwareUpdate' -Namespace 'root/ccm/ClientSDK' -ClientOnly -Property @{
                        ArticleID       = '5050009'
                        EvaluationState = [uint32]1
                        ComplianceState = [uint32]0
                    }
                }
                return @()
            }
            Mock -ModuleName ADOpsKit Invoke-CimMethod { [pscustomobject]@{ ReturnValue = 0 } }

            $outDir = Join-Path $TestDrive 'whatif-logs'
            $res = @(Install-ADComputerUpdate -SearchBase 'OU=Servers,DC=contoso,DC=com' -KBId 'KB5050009' -OutputFolder $outDir -AllowReboot -WhatIf)

            $res[0].Status | Should -Be 'WhatIf'
            Should -Invoke -ModuleName ADOpsKit Invoke-CimMethod -Times 0 -ParameterFilter { $MethodName -eq 'InstallUpdates' }
            Should -Invoke -ModuleName ADOpsKit Invoke-CimMethod -Times 0 -ParameterFilter { $MethodName -eq 'Reboot' }
            $outDir | Should -Not -Exist
        }

        It "Initiates reboot only when -AllowReboot is set and PendingReboot is true" {
            Mock -ModuleName ADOpsKit Import-Module { } -ParameterFilter { $Name -eq 'ActiveDirectory' }
            Mock -ModuleName ADOpsKit Get-ADComputer {
                [pscustomobject]@{ Name = 'SRV-REBOOT'; DNSHostName = 'SRV-REBOOT.contoso.com'; Enabled = $true }
            }
            Mock -ModuleName ADOpsKit Test-ADOKTcpPort { $true }
            Mock -ModuleName ADOpsKit New-ADOKDcomCimSession {
                New-CimSession -ComputerName $ComputerName -SessionOption (New-CimSessionOption -Protocol Dcom) -SkipTestConnection
            }
            Mock -ModuleName ADOpsKit Remove-CimSession { }
            Mock -ModuleName ADOpsKit Test-ADOKPendingReboot { $true }
            Mock -ModuleName ADOpsKit Write-Host { }
            Mock -ModuleName ADOpsKit Get-CimInstance {
                if ($ClassName -eq 'Win32_QuickFixEngineering') {
                    return [pscustomobject]@{ HotFixID = 'KB5050009' }
                }
                if ($ClassName -eq 'Win32_OperatingSystem') {
                    return New-CimInstance -ClassName 'Win32_OperatingSystem' -ClientOnly -Property @{ CSName = 'SRV-REBOOT' }
                }
                return @()
            }
            Mock -ModuleName ADOpsKit Invoke-CimMethod { [pscustomobject]@{ ReturnValue = 0 } }

            $outDir = Join-Path $TestDrive 'reboot-logs'
            $res = @(Install-ADComputerUpdate -SearchBase 'OU=Servers,DC=contoso,DC=com' -KBId 'KB5050009' -OutputFolder $outDir -AllowReboot -Confirm:$false)

            $res[0].Status | Should -Be 'AlreadyInstalledPendingReboot'
            $res[0].RebootAction | Should -Be 'RebootInitiated'
            Should -Invoke -ModuleName ADOpsKit Invoke-CimMethod -Times 1 -ParameterFilter { $MethodName -eq 'Reboot' }
        }
    }
}

Describe 'Install-ADComputerUpdate when nothing may be installed' {
    BeforeAll {
        if (-not (Get-Command Get-ADComputer -ErrorAction SilentlyContinue)) {
            function global:Get-ADComputer { param([string]$SearchBase, [string]$Filter, [string[]]$Properties) }
        }
    }
    BeforeEach {
        Mock -ModuleName ADOpsKit Import-Module { } -ParameterFilter { $Name -eq 'ActiveDirectory' }
        Mock -ModuleName ADOpsKit Get-ADComputer { [pscustomobject]@{ Name = 'SRV01'; DNSHostName = 'SRV01.contoso.com'; Enabled = $true } }
        Mock -ModuleName ADOpsKit Test-ADOKTcpPort { $true }
        Mock -ModuleName ADOpsKit New-ADOKDcomCimSession {
            New-CimSession -ComputerName $ComputerName -SessionOption (New-CimSessionOption -Protocol Dcom) -SkipTestConnection
        }
        Mock -ModuleName ADOpsKit Remove-CimSession { }
        Mock -ModuleName ADOpsKit Test-ADOKPendingReboot { $false }
        Mock -ModuleName ADOpsKit Write-Host { }
        Mock -ModuleName ADOpsKit Invoke-CimMethod { [pscustomobject]@{ ReturnValue = 0 } }
    }

    It 'says the SCCM client is unavailable and installs nothing' {
        Mock -ModuleName ADOpsKit Get-CimInstance {
            if ($ClassName -eq 'CCM_SoftwareUpdate') { throw 'Invalid namespace' }
        }
        $result = Install-ADComputerUpdate -SearchBase 'OU=Servers,DC=contoso,DC=com' -KBId 'KB5050009' -OutputFolder (Join-Path $TestDrive 'nosccm') -Confirm:$false
        $result.Status | Should -Be 'Error'
        $result.SccmEvaluationState | Should -Be 'ClientUnavailable'
        $result.Details | Should -Match 'SCCM client could not be queried'
        Should -Invoke -ModuleName ADOpsKit Invoke-CimMethod -Times 0 -Exactly
    }

    It 'installs nothing under -WhatIf when the update is available' {
        Mock -ModuleName ADOpsKit Get-CimInstance {
            if ($ClassName -eq 'CCM_SoftwareUpdate') {
                New-CimInstance -ClassName 'CCM_SoftwareUpdate' -Namespace 'root/ccm/ClientSDK' -ClientOnly -Property @{
                    ArticleID = '5050009'; EvaluationState = [uint32]1; ComplianceState = [uint32]0
                }
            }
        }
        $result = Install-ADComputerUpdate -SearchBase 'OU=Servers,DC=contoso,DC=com' -KBId 'KB5050009' -OutputFolder (Join-Path $TestDrive 'whatif') -WhatIf
        $result.Details | Should -Match 'Skipped under -WhatIf'
        Should -Invoke -ModuleName ADOpsKit Invoke-CimMethod -Times 0 -Exactly
    }
}
