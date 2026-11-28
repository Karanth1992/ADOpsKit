@{
    ExcludeRules = @(
        'PSAvoidUsingWriteHost',
        'PSAvoidUsingWMICmdlet',
        'PSUseSingularNouns',
        'PSUseShouldProcessForStateChangingFunctions',
        'PSUseBOMForUnicodeEncodedFile',
        'PSAvoidUsingEmptyCatchBlock',
        'PSAvoidUsingPlainTextForPassword'
    )

    # Every command, parameter and syntax element must exist on BOTH Windows
    # PowerShell 5.1 and PowerShell 7. Added in 1.6.0 after 1.5.1/1.5.2 shipped
    # New-Item -LiteralPath (not a New-Item parameter on either version) in 13
    # of 14 functions, and Get-WmiObject / Get-Service -ComputerName calls that
    # do not exist in PowerShell 7. These rules flag all of those.
    Rules = @{
        PSUseCompatibleCommands = @{
            Enable         = $true
            TargetProfiles = @(
                'win-8_x64_10.0.17763.0_5.1.17763.316_x64_4.0.30319.42000_framework',
                'win-8_x64_10.0.17763.0_7.0.0_x64_3.1.2_core'
            )
        }
        PSUseCompatibleSyntax = @{
            Enable         = $true
            TargetVersions = @('5.1', '7.0')
        }
    }
}
