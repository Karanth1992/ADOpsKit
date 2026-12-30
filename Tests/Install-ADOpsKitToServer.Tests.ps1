Describe 'Install-ADOpsKitToServer (local folder, no server needed)' {
    BeforeAll {
        $script:installer = Join-Path $PSScriptRoot '..\Tools\Install-ADOpsKitToServer.ps1'
        $script:root = Join-Path $TestDrive 'Modules'
        New-Item -ItemType Directory -Path $script:root | Out-Null
    }

    It 'changes nothing under -WhatIf' {
        (& $script:installer -ModulesPath $script:root -WhatIf).Status | Should -Be 'WhatIf'
        @(Get-ChildItem -LiteralPath $script:root) | Should -BeNullOrEmpty
    }

    It 'installs a copy that imports with all functions' {
        $result = & $script:installer -ModulesPath $script:root
        $result.Status | Should -Be 'Installed'
        $manifest = Join-Path $result.Path 'ADOpsKit.psd1'
        $expected = (Import-PowerShellDataFile -LiteralPath $manifest).FunctionsToExport.Count
        $count = powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "(Import-Module '$manifest' -PassThru).ExportedFunctions.Count"
        [int]$count | Should -Be $expected
        Join-Path $result.Path 'Tests' | Should -Not -Exist
    }

    It 'does not replace an installed version without -Force' {
        (& $script:installer -ModulesPath $script:root).Status | Should -Be 'Skipped'
        (& $script:installer -ModulesPath $script:root -Force).Status | Should -Be 'Installed'
    }

    It 'reports an unreachable target instead of throwing' {
        $result = & $script:installer -ModulesPath (Join-Path $TestDrive 'missing') -WarningAction SilentlyContinue
        $result.Status | Should -Be 'Failed'
    }
}
