Import-Module "$PSScriptRoot\..\ADOpsKit.psd1" -Force -ErrorAction Stop

BeforeAll {
    # Keep test runs out of the real C:\ADOpsKit\Logs.
    $env:ADOPSKIT_LOG_PATH = Join-Path $TestDrive 'logs'
}

Describe "Get-InsecureLDAPBinds" {

    Context "Parameter defaults" {

        It "Should default Hours to 24" {
            $ast   = (Get-Command Get-InsecureLDAPBinds).ScriptBlock.Ast
            $param = $ast.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'Hours' }
            $param.DefaultValue.ToString() | Should -Be '24'
        }

        It "Should default OutputPath to C:\ADOpsKit\Reports\Get-InsecureLDAPBinds" {
            $ast   = (Get-Command Get-InsecureLDAPBinds).ScriptBlock.Ast
            $param = $ast.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'OutputPath' }
            $param.DefaultValue.ToString() | Should -Match 'C:\\ADOpsKit\\Reports\\Get-InsecureLDAPBinds'
        }
    }

    Context "Execution with mocked AD and WMI (runs in CI, no domain needed)" {
        # Executes the real event parsing, folder creation and CSV export with
        # only discovery, the reachability checks and the CIM query mocked.

        BeforeAll {
            if (-not (Get-Command Get-ADDomainController -ErrorAction SilentlyContinue)) {
                function global:Get-ADDomainController { param([string]$Filter) }
            }
        }

        It "Parses IPv4 and IPv6 event 2889 clients and writes them to a new folder" {
            Mock -ModuleName ADOpsKit Get-ADDomainController { [pscustomobject]@{ HostName = 'DC01.test.local' } }
            Mock -ModuleName ADOpsKit Test-Connection { $true }
            Mock -ModuleName ADOpsKit Test-ADOKTcpPort { $true }
            Mock -ModuleName ADOpsKit Write-Host { }
            Mock -ModuleName ADOpsKit Get-ADOKCimInstance {
                @(
                    [pscustomobject]@{ TimeGenerated = (Get-Date).AddHours(-1); InsertionStrings = @('127.0.0.1:50123', 'TEST\svc-app', '0') },
                    [pscustomobject]@{ TimeGenerated = (Get-Date).AddHours(-2); InsertionStrings = @('[::1]:50124', 'TEST\svc-old', '1') },
                    [pscustomobject]@{ TimeGenerated = (Get-Date).AddDays(-10); InsertionStrings = @('127.0.0.1:1', 'TEST\too-old', '0') }
                )
            }

            $out = Join-Path $TestDrive 'ldap-new'
            Get-InsecureLDAPBinds -Hours 24 -OutputPath $out

            $out | Should -Exist
            $csv = Get-ChildItem -LiteralPath $out -Filter '*_InsecureLDAPBinds.csv' | Select-Object -First 1
            $csv | Should -Not -BeNullOrEmpty
            $rows = @(Import-Csv -LiteralPath $csv.FullName)
            $rows.Count | Should -Be 2                      # the 10-day-old event is outside -Hours 24
            ($rows | Where-Object User -eq 'TEST\svc-app').IPAddress | Should -Be '127.0.0.1'
            ($rows | Where-Object User -eq 'TEST\svc-app').BindType  | Should -Be 'Unsigned'
            ($rows | Where-Object User -eq 'TEST\svc-old').IPAddress | Should -Be '::1'
            ($rows | Where-Object User -eq 'TEST\svc-old').Port      | Should -Be '50124'
            ($rows | Where-Object User -eq 'TEST\svc-old').BindType  | Should -Be 'Simple'
        }
    }

    Context "Output directory auto-creation" -Tag 'Integration' {

        It "Should create OutputPath directory if it does not exist" {
            $testPath = "C:\ADOpsKit\Reports\Get-InsecureLDAPBinds-Test-$(Get-Random)"
            try {
                Get-InsecureLDAPBinds -OutputPath $testPath -Hours 1
                $testPath | Should -Exist
            } finally {
                if (Test-Path $testPath) { Remove-Item $testPath -Recurse -Force }
            }
        }
    }
}
