Import-Module "$PSScriptRoot\..\ADOpsKit.psd1" -Force -ErrorAction Stop

BeforeAll {
    # Keep test runs out of the real C:\Temp\Reports.
    $env:ADOPSKIT_LOG_PATH = Join-Path $TestDrive 'logs'
    if (-not (Get-Command Get-ADDomainController -ErrorAction SilentlyContinue)) {
        function global:Get-ADDomainController { param([string]$Filter) }
    }
}

Describe 'Operational logging' {
    BeforeEach {
        $env:ADOPSKIT_LOG_PATH = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:ADOPSKIT_LOG_RETENTION_DAYS = $null
    }

    It 'writes start, entry and end lines to a per-function daily file' {
        InModuleScope ADOpsKit {
            $null = Start-ADOKLog -FunctionName 'Test-Thing' -BoundParameters @{ Domain = 'contoso.com' }
            Write-ADOKLog -Message 'checked DC01'
            Stop-ADOKLog
        }
        $file = Get-ChildItem -LiteralPath $env:ADOPSKIT_LOG_PATH -Filter 'Test-Thing_*.log'
        $text = Get-Content -LiteralPath $file.FullName -Raw
        $text | Should -Match 'START .*Domain=contoso\.com'
        $text | Should -Match '\[INFO\] \[\w{8}\] checked DC01'
        $text | Should -Match 'END duration='
    }

    It 'never writes secrets' {
        InModuleScope ADOpsKit {
            $secure = ConvertTo-SecureString 'Sup3rSecret!' -AsPlainText -Force
            Start-ADOKLog -FunctionName 'Test-Thing' -BoundParameters @{
                SmtpPassword    = 'Sup3rSecret!'
                Other           = $secure
                SlackWebhookUrl = 'https://hooks.example.com/abc'
            }
            Stop-ADOKLog
        }
        $text = Get-Content -Path (Join-Path $env:ADOPSKIT_LOG_PATH '*.log') -Raw
        $text | Should -Not -Match 'Sup3rSecret|hooks\.example\.com'
        $text | Should -Match 'SmtpPassword=\*\*\*'
    }

    It 'still logs and marks entries under -WhatIf' {
        InModuleScope ADOpsKit {
            $WhatIfPreference = $true
            Start-ADOKLog -FunctionName 'Test-Thing' -IsWhatIf $true
            Stop-ADOKLog
        }
        Get-Content -Path (Join-Path $env:ADOPSKIT_LOG_PATH '*.log') -Raw | Should -Match '\[WhatIf\] START'
    }

    It 'does not throw when the log folder cannot be created' {
        $blocker = Join-Path $TestDrive 'a-file'
        Set-Content -LiteralPath $blocker -Value 'x'
        $env:ADOPSKIT_LOG_PATH = Join-Path $blocker 'logs'
        {
            InModuleScope ADOpsKit {
                Start-ADOKLog -FunctionName 'Test-Thing' -WarningAction SilentlyContinue 3>$null
                Write-ADOKLog -Message 'x' 3>$null
                Stop-ADOKLog 3>$null
            } 3>$null
        } | Should -Not -Throw
    }

    It 'removes only this function''s expired logs' {
        New-Item -ItemType Directory -Path $env:ADOPSKIT_LOG_PATH -Force | Out-Null
        $old = Join-Path $env:ADOPSKIT_LOG_PATH 'Test-Thing_20200101.log'
        $keep = Join-Path $env:ADOPSKIT_LOG_PATH 'Get-Other_20200101.log'
        foreach ($path in $old, $keep) {
            Set-Content -LiteralPath $path -Value 'x'
            (Get-Item -LiteralPath $path).LastWriteTime = (Get-Date).AddDays(-90)
        }
        InModuleScope ADOpsKit {
            Start-ADOKLog -FunctionName 'Test-Thing'
            Stop-ADOKLog
        }
        Test-Path -LiteralPath $old | Should -BeFalse
        Test-Path -LiteralPath $keep | Should -BeTrue
    }

    It 'logs warnings and errors raised inside a public function' {
        Mock -ModuleName ADOpsKit Get-ADDomainController { throw 'simulated discovery failure' }
        { Test-DCPortHealth -ExportPath (Join-Path $TestDrive 'p.csv') } | Should -Throw
        $text = Get-Content -Path (Join-Path $env:ADOPSKIT_LOG_PATH 'Test-DCPortHealth_*.log') -Raw
        $text | Should -Match '\[ERROR\].*simulated discovery failure'
        $text | Should -Match 'END \(with errors\)'
    }
}

Describe 'Default log folder' {
    It 'is C:\Temp\Reports unless ADOPSKIT_LOG_PATH is set' {
        $saved = $env:ADOPSKIT_LOG_PATH
        try {
            $env:ADOPSKIT_LOG_PATH = $null
            InModuleScope ADOpsKit { Get-ADOKLogFolder } | Should -Be 'C:\Temp\Reports'
        }
        finally { $env:ADOPSKIT_LOG_PATH = $saved }
    }
}
