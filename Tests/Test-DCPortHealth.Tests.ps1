Import-Module "$PSScriptRoot\..\ADOpsKit.psd1" -Force -ErrorAction Stop

BeforeAll {
    # Keep test runs out of the real C:\ADOpsKit\Logs.
    $env:ADOPSKIT_LOG_PATH = Join-Path $TestDrive 'logs'
}

Describe "Test-DCPortHealth" {

    Context "Parameter defaults" {

        It "Should default ExportPath to C:\ADOpsKit\Reports\Test-DCPortHealth\" {
            $ast   = (Get-Command Test-DCPortHealth).ScriptBlock.Ast
            $param = $ast.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'ExportPath' }
            $param.DefaultValue.ToString() | Should -Match 'C:\\ADOpsKit\\Reports\\Test-DCPortHealth'
        }

        It "Should default TimeoutSeconds to 3" {
            $ast   = (Get-Command Test-DCPortHealth).ScriptBlock.Ast
            $param = $ast.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'TimeoutSeconds' }
            $param.DefaultValue.ToString() | Should -Be '3'
        }
    }

    Context "Execution with mocked AD (runs in CI, no domain needed)" {
        # These tests execute the function body for real - folder creation,
        # Export-Csv, summary logic - with only AD discovery and the TCP probe
        # mocked. A run like this would have caught the 1.5.1 regression where
        # New-Item -LiteralPath (not a New-Item parameter) crashed every run.

        BeforeAll {
            # The ActiveDirectory module is not installed on CI runners; a stub
            # makes the command exist so Pester can mock it.
            if (-not (Get-Command Get-ADDomainController -ErrorAction SilentlyContinue)) {
                function global:Get-ADDomainController { param([string]$Filter) }
            }
        }

        It "Creates a missing export folder and writes one row per DC and port" {
            Mock -ModuleName ADOpsKit Get-ADDomainController {
                [pscustomobject]@{ HostName = 'DC01.test.local'; Site = 'SiteA' }
            }
            Mock -ModuleName ADOpsKit Test-ADOKTcpPort { $Port -ne 3389 }
            Mock -ModuleName ADOpsKit Write-Host { }

            $csvPath = Join-Path $TestDrive 'new-folder\ports.csv'
            Test-DCPortHealth -TimeoutSeconds 1 -ExportPath $csvPath

            $csvPath | Should -Exist
            $rows = @(Import-Csv -LiteralPath $csvPath)
            $rows.Count | Should -Be 13
            ($rows | Where-Object Port -eq '3389').Status | Should -Be 'Closed'
            ($rows | Where-Object Port -eq '389').Status | Should -Be 'Open'
        }

        It "Writes an error instead of reporting 'All ports open' when no DC is found" {
            Mock -ModuleName ADOpsKit Get-ADDomainController { }
            Mock -ModuleName ADOpsKit Write-Host { }

            $err = $null
            Test-DCPortHealth -ExportPath (Join-Path $TestDrive 'none.csv') -ErrorVariable err -ErrorAction SilentlyContinue
            ($err | Select-Object -First 1).Exception.Message | Should -Match 'No domain controllers'
            Should -Invoke -ModuleName ADOpsKit Write-Host -Times 0 -ParameterFilter { "$Object" -match 'All ports open' }
            Join-Path $TestDrive 'none.csv' | Should -Not -Exist
        }
    }

    Context "Integration - requires domain connectivity" -Tag 'Integration' {

        It "Should create the output CSV file" {
            $outPath = "C:\ADOpsKit\Reports\Test-DCPortHealth\$(Get-Date -Format 'yyyy-MM-dd')_DCPortHealth.csv"
            Test-DCPortHealth
            $outPath | Should -Exist
        }

        It "Should return results with a Service column that is never null" {
            $csv = Import-Csv "C:\ADOpsKit\Reports\Test-DCPortHealth\$(Get-Date -Format 'yyyy-MM-dd')_DCPortHealth.csv"
            $csv | ForEach-Object {
                $_.Service | Should -Not -BeNullOrEmpty
            }
        }

        It "Should report results for port 389 (LDAP)" {
            $csv = Import-Csv "C:\ADOpsKit\Reports\Test-DCPortHealth\$(Get-Date -Format 'yyyy-MM-dd')_DCPortHealth.csv"
            $ldap = $csv | Where-Object { $_.Port -eq '389' }
            $ldap | Should -Not -BeNullOrEmpty
        }

        It "Should report results for port 88 (Kerberos)" {
            $csv = Import-Csv "C:\ADOpsKit\Reports\Test-DCPortHealth\$(Get-Date -Format 'yyyy-MM-dd')_DCPortHealth.csv"
            $kerb = $csv | Where-Object { $_.Port -eq '88' }
            $kerb | Should -Not -BeNullOrEmpty
        }

        It "Should have at least one DC in results" {
            $csv = Import-Csv "C:\ADOpsKit\Reports\Test-DCPortHealth\$(Get-Date -Format 'yyyy-MM-dd')_DCPortHealth.csv"
            ($csv | Select-Object -ExpandProperty DomainController -Unique).Count | Should -BeGreaterThan 0
        }
    }
}
