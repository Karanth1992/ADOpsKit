Import-Module "$PSScriptRoot\..\ADOpsKit.psd1" -Force -ErrorAction Stop

BeforeAll {
    # Keep test runs out of the real C:\ADOpsKit\Logs.
    $env:ADOPSKIT_LOG_PATH = Join-Path $TestDrive 'logs'
}

Describe "Get-ADUpdateComplianceReport" {

    Context "Function shape and parameter validation" {

        It "Should support CmdletBinding and -WhatIf (SupportsShouldProcess)" {
            $cmd = Get-Command Get-ADUpdateComplianceReport
            $cmd.CmdletBinding | Should -BeTrue
            $cmd.Parameters.ContainsKey('WhatIf') | Should -BeTrue
        }

        It "Should default OutputFolder to C:\ADOpsKit\Reports\Get-ADUpdateComplianceReport" {
            $ast   = (Get-Command Get-ADUpdateComplianceReport).ScriptBlock.Ast
            $param = $ast.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'OutputFolder' }
            $param.DefaultValue.ToString() | Should -Match 'C:\\ADOpsKit\\Reports\\Get-ADUpdateComplianceReport'
        }

        It "Should reject an invalid KBId format" {
            { Get-ADUpdateComplianceReport -SearchBase 'OU=Servers,DC=contoso,DC=com' -KBId 'BADKB' } |
                Should -Throw '*Invalid KBId*'
        }

        It "Should throw when -SmtpServer is provided without -From" {
            { Get-ADUpdateComplianceReport -SearchBase 'OU=Servers,DC=contoso,DC=com' -KBId 'KB5050009' -SmtpServer 'smtp.contoso.com' -To 'ops@contoso.com' } |
                Should -Throw '*-From*'
        }

        It "Should throw when -SmtpServer is provided without -To" {
            { Get-ADUpdateComplianceReport -SearchBase 'OU=Servers,DC=contoso,DC=com' -KBId 'KB5050009' -SmtpServer 'smtp.contoso.com' -From 'adops@contoso.com' } |
                Should -Throw '*-To*'
        }
    }

    Context "Execution with mocked AD, DCOM CIM, and SMTP (runs in CI, no domain needed)" {

        BeforeAll {
            if (-not (Get-Command Get-ADComputer -ErrorAction SilentlyContinue)) {
                function global:Get-ADComputer {
                    param([string]$SearchBase, [string]$Filter, [string[]]$Properties)
                }
            }
        }

        It "Prompts for OU and KB ID when omitted and generates HTML/CSV reports" {
            Mock -ModuleName ADOpsKit Read-Host {
                if ($Prompt -match 'OU') { return 'OU=Servers,DC=contoso,DC=com' }
                return 'KB5050009'
            }
            Mock -ModuleName ADOpsKit Import-Module { } -ParameterFilter { $Name -eq 'ActiveDirectory' }
            Mock -ModuleName ADOpsKit Get-ADComputer {
                [pscustomobject]@{ Name = 'SRV01'; DNSHostName = 'SRV01.contoso.com'; OperatingSystem = 'Windows Server 2022'; Enabled = $true }
            }
            Mock -ModuleName ADOpsKit Test-ADOKTcpPort { $true }
            Mock -ModuleName ADOpsKit New-ADOKDcomCimSession {
                New-CimSession -ComputerName $ComputerName -SessionOption (New-CimSessionOption -Protocol Dcom) -SkipTestConnection
            }
            Mock -ModuleName ADOpsKit Remove-CimSession { }
            Mock -ModuleName ADOpsKit Test-ADOKPendingReboot { $false }
            Mock -ModuleName ADOpsKit Write-Host { }
            Mock -ModuleName ADOpsKit Get-CimInstance {
                if ($ClassName -eq 'Win32_QuickFixEngineering') {
                    return [pscustomobject]@{ HotFixID = 'KB5050009'; InstalledOn = '2026-12-19' }
                }
                return @()
            }

            $outDir = Join-Path $TestDrive 'prompt-report'
            $res = @(Get-ADUpdateComplianceReport -OutputFolder $outDir)

            $res.Count | Should -Be 1
            $res[0].Status | Should -Be 'Installed'
            Should -Invoke -ModuleName ADOpsKit Read-Host -Times 2
            Get-ChildItem -LiteralPath $outDir -Filter '*_UpdateCompliance_KB5050009.html' | Should -Not -BeNullOrEmpty
            Get-ChildItem -LiteralPath $outDir -Filter '*_UpdateCompliance_KB5050009.csv' | Should -Not -BeNullOrEmpty
        }

        It "Classifies mixed compliance states, escapes HTML, and emails HTML + CSV attachment" {
            Mock -ModuleName ADOpsKit Import-Module { } -ParameterFilter { $Name -eq 'ActiveDirectory' }
            Mock -ModuleName ADOpsKit Get-ADComputer {
                @(
                    [pscustomobject]@{ Name = 'SRV-OK';      DNSHostName = 'SRV-OK.contoso.com';      OperatingSystem = 'Windows Server 2022'; Enabled = $true },
                    [pscustomobject]@{ Name = 'SRV-REBOOT';  DNSHostName = 'SRV-REBOOT.contoso.com';  OperatingSystem = 'Windows Server 2022'; Enabled = $true },
                    [pscustomobject]@{ Name = 'SRV-FAIL';    DNSHostName = 'SRV-FAIL.contoso.com';    OperatingSystem = 'Windows Server <2019>'; Enabled = $true },
                    [pscustomobject]@{ Name = 'SRV-MISS';    DNSHostName = 'SRV-MISS.contoso.com';    OperatingSystem = 'Windows Server 2022'; Enabled = $true },
                    [pscustomobject]@{ Name = 'SRV-OFFLINE'; DNSHostName = 'SRV-OFFLINE.contoso.com'; OperatingSystem = 'Windows Server 2022'; Enabled = $true }
                )
            }
            Mock -ModuleName ADOpsKit Test-ADOKTcpPort { $ComputerName -ne 'SRV-OFFLINE.contoso.com' }
            Mock -ModuleName ADOpsKit New-ADOKDcomCimSession {
                New-CimSession -ComputerName $ComputerName -SessionOption (New-CimSessionOption -Protocol Dcom) -SkipTestConnection
            }
            Mock -ModuleName ADOpsKit Remove-CimSession { }
            Mock -ModuleName ADOpsKit Test-ADOKPendingReboot { $CimSession.ComputerName -eq 'SRV-REBOOT.contoso.com' }
            Mock -ModuleName ADOpsKit Write-Host { }
            Mock -ModuleName ADOpsKit Send-MailMessage { }
            Mock -ModuleName ADOpsKit Get-CimInstance {
                if ($ClassName -eq 'Win32_QuickFixEngineering') {
                    if ($CimSession.ComputerName -in @('SRV-OK.contoso.com', 'SRV-REBOOT.contoso.com')) {
                        return [pscustomobject]@{ HotFixID = 'KB5050009'; InstalledOn = '2026-12-19' }
                    }
                    return @()
                }
                if ($ClassName -eq 'CCM_SoftwareUpdate') {
                    if ($CimSession.ComputerName -eq 'SRV-FAIL.contoso.com') {
                        return [pscustomobject]@{ ArticleID = '5050009'; EvaluationState = 13; ComplianceState = 0 }
                    }
                    if ($CimSession.ComputerName -eq 'SRV-MISS.contoso.com') {
                        return [pscustomobject]@{ ArticleID = '5050009'; EvaluationState = 1; ComplianceState = 0 }
                    }
                    return @()
                }
            }

            $outDir = Join-Path $TestDrive 'email-report'
            $res = @(Get-ADUpdateComplianceReport `
                -SearchBase 'OU=Servers,DC=contoso,DC=com' `
                -KBId 'KB5050009' `
                -OutputFolder $outDir `
                -SmtpServer 'smtp.contoso.com' `
                -From 'adops@contoso.com' `
                -To 'ops@contoso.com')

            $res.Count | Should -Be 5
            ($res | Where-Object ComputerName -eq 'SRV-OK.contoso.com').Status | Should -Be 'Installed'
            ($res | Where-Object ComputerName -eq 'SRV-REBOOT.contoso.com').Status | Should -Be 'InstalledPendingReboot'
            ($res | Where-Object ComputerName -eq 'SRV-FAIL.contoso.com').Status | Should -Be 'Failed'
            ($res | Where-Object ComputerName -eq 'SRV-MISS.contoso.com').Status | Should -Be 'Missing'
            ($res | Where-Object ComputerName -eq 'SRV-OFFLINE.contoso.com').Status | Should -Be 'Offline'
            # Failed rows should be surfaced first
            $res[0].Status | Should -Be 'Failed'

            $htmlFile = Get-ChildItem -LiteralPath $outDir -Filter '*_UpdateCompliance_KB5050009.html' | Select-Object -First 1
            $htmlContent = Get-Content -LiteralPath $htmlFile.FullName -Raw
            $htmlContent | Should -Match '40%'
            $htmlContent | Should -Match '&lt;2019&gt;'
            $htmlContent | Should -Not -Match '<2019>'

            Should -Invoke -ModuleName ADOpsKit Send-MailMessage -Times 1 -ParameterFilter {
                $BodyAsHtml -eq $true -and $Subject -match 'KB5050009' -and $Subject -match '40%'
            }
        }

        It "Writes an error and creates no files when no computers are found in the OU" {
            Mock -ModuleName ADOpsKit Import-Module { } -ParameterFilter { $Name -eq 'ActiveDirectory' }
            Mock -ModuleName ADOpsKit Get-ADComputer { }
            Mock -ModuleName ADOpsKit Write-Host { }

            $err = $null
            $outDir = Join-Path $TestDrive 'empty-report'
            Get-ADUpdateComplianceReport -SearchBase 'OU=Empty,DC=contoso,DC=com' -KBId 'KB5050009' -OutputFolder $outDir -ErrorVariable err -ErrorAction SilentlyContinue

            ($err | Select-Object -First 1).Exception.Message | Should -Match 'No computers were found'
            $outDir | Should -Not -Exist
        }
    }
}
