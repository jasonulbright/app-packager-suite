#Requires -Modules Pester

# Get-SuiteErrorText. The console library is not used here: a stand-in type answers, so the tests give the
# same result with and without a console.

BeforeAll {
    Import-Module "$PSScriptRoot\..\SuiteCommon\SuiteCommon.psd1" -Force -DisableNameChecking
}

Describe 'Get-SuiteErrorText without the console library' {
    BeforeEach {
        & (Get-Module SuiteCommon) { $script:SuiteErrorTextType = $false }
    }

    It 'gives no text for <Name>' -ForEach @(
        @{ Name = 'zero'; Code = 0 }
        @{ Name = 'nothing'; Code = $null }
        @{ Name = 'an empty text'; Code = '' }
        @{ Name = 'a word'; Code = 'failed' }
        @{ Name = 'a number above 32 bits'; Code = 4294967296 }
        @{ Name = 'a Configuration Manager code'; Code = '0x87D00324' }
    ) {
        Get-SuiteErrorText -Code $Code | Should -BeExactly ''
    }

    It 'gives the Windows text for <Name>' -ForEach @(
        @{ Name = 'a Windows error code'; Code = 5 }
        @{ Name = 'the HRESULT form in hexadecimal'; Code = '0x80070005' }
        @{ Name = 'the signed HRESULT form'; Code = -2147024891 }
        @{ Name = 'the unsigned HRESULT form'; Code = 2147942405 }
    ) {
        Get-SuiteErrorText -Code $Code | Should -BeExactly ([System.ComponentModel.Win32Exception]5).Message
    }
}

Describe 'Get-SuiteErrorText with the console library' {
    BeforeAll {
        class SuiteErrorTextStandIn {
            static [string] GetErrorMessage([string]$code, [string]$culture) {
                if ($code -eq '-2016410844') { return "The application was not detected after installation completed.`r`n" }
                if ($code -eq '-1') { return 'Script execution failed with error code -1' }
                return "Unknown Error ($code)"
            }
        }
        & (Get-Module SuiteCommon) { param($type) $script:SuiteErrorTextType = $type } ([SuiteErrorTextStandIn])
    }
    AfterAll {
        & (Get-Module SuiteCommon) { $script:SuiteErrorTextType = $null }
    }

    It 'asks with the signed number and trims the text' {
        Get-SuiteErrorText -Code '0x87D00324' | Should -BeExactly 'The application was not detected after installation completed.'
    }

    It 'gives no text when the library does not know the code (<Code>)' -ForEach @(
        @{ Code = 2278555647 }
        @{ Code = -1 }
    ) {
        Get-SuiteErrorText -Code $Code | Should -BeExactly ''
    }

    It 'falls back to the Windows text when the library does not know a Windows code' {
        Get-SuiteErrorText -Code 5 | Should -BeExactly ([System.ComponentModel.Win32Exception]5).Message
    }
}

Describe 'Get-SuiteErrorText console library location' {
    BeforeAll {
        & (Get-Module SuiteCommon) { $script:SuiteErrorTextType = $null }
        Mock -ModuleName SuiteCommon Resolve-ConfigurationManagerModulePath { Join-Path $TestDrive 'ConfigurationManager.psd1' }
    }
    AfterAll {
        & (Get-Module SuiteCommon) { $script:SuiteErrorTextType = $null }
    }

    It 'asks the module path resolver once, and gives the Windows text when no library is there' {
        Get-SuiteErrorText -Code 5 | Should -BeExactly ([System.ComponentModel.Win32Exception]5).Message
        Get-SuiteErrorText -Code 5 | Should -BeExactly ([System.ComponentModel.Win32Exception]5).Message
        Should -Invoke -ModuleName SuiteCommon Resolve-ConfigurationManagerModulePath -Times 1 -Exactly -Scope Describe
    }
}
