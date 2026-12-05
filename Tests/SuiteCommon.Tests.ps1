#Requires -Modules Pester

<#
.SYNOPSIS
    Pester 5.x tests for the SuiteCommon shared module.

.DESCRIPTION
    Covers logging, settings persistence, and the CM connection functions
    with mocked CM cmdlets. No Configuration Manager site, network, or elevation required.

.EXAMPLE
    Invoke-Pester .\SuiteCommon.Tests.ps1
#>

BeforeAll {
    Import-Module "$PSScriptRoot\..\SuiteCommon\SuiteCommon.psd1" -Force -DisableNameChecking

    # Connect-CMSite resolves Get-CMSite through the module's fallback to the
    # global scope; a global stub makes the command mockable without a CM
    # console in the test session.
    function global:Get-CMSite { param([string]$SiteCode) throw 'stub Get-CMSite reached without a mock' }
    function global:Invoke-CMWmiQuery { [CmdletBinding(SupportsShouldProcess)] param($Query) if ($PSCmdlet.ShouldProcess($Query)) { throw 'stub Invoke-CMWmiQuery reached without a mock' } }
    # The tests set and remove this variable of the process. The value that it had comes back at the end.
    $script:SavedProvider = $env:SUITE_CM_PROVIDER
}

AfterAll {
    Remove-Item -LiteralPath 'function:\Get-CMSite', 'function:\Invoke-CMWmiQuery' -ErrorAction SilentlyContinue
    $env:SUITE_CM_PROVIDER = $script:SavedProvider
}

# ============================================================================
# Write-Log / Initialize-Logging
# ============================================================================

Describe 'Write-Log' {
    It 'writes formatted message to log file' {
        $logFile = Join-Path $TestDrive 'test.log'
        Initialize-Logging -LogPath $logFile
        Write-Log 'Hello world' -Quiet
        (Get-Content -LiteralPath $logFile -Raw) | Should -Match '\[INFO \] Hello world'
    }

    It 'tags WARN messages correctly' {
        $logFile = Join-Path $TestDrive 'warn.log'
        Initialize-Logging -LogPath $logFile
        Write-Log 'Slow' -Level WARN -Quiet
        (Get-Content -LiteralPath $logFile -Raw) | Should -Match '\[WARN \] Slow'
    }

    It 'tags ERROR messages correctly' {
        $logFile = Join-Path $TestDrive 'error.log'
        Initialize-Logging -LogPath $logFile
        Write-Log 'Boom' -Level ERROR -Quiet
        (Get-Content -LiteralPath $logFile -Raw) | Should -Match '\[ERROR\] Boom'
    }

    It 'writes DEBUG lines to the log file even when verbose is off' {
        $logFile = Join-Path $TestDrive 'debug.log'
        Initialize-Logging -LogPath $logFile
        Write-Log 'Trace detail' -Level DEBUG
        (Get-Content -LiteralPath $logFile -Raw) | Should -Match '\[DEBUG\] Trace detail'
    }

    It 'accepts empty string message' {
        $logFile = Join-Path $TestDrive 'empty.log'
        Initialize-Logging -LogPath $logFile
        { Write-Log '' -Quiet } | Should -Not -Throw
    }
}

Describe 'Initialize-Logging' {
    It 'creates log file with header line' {
        $logFile = Join-Path $TestDrive 'init.log'
        Initialize-Logging -LogPath $logFile
        Test-Path -LiteralPath $logFile | Should -BeTrue
        (Get-Content -LiteralPath $logFile -Raw) | Should -Match '\[INFO \] === Log initialized ==='
    }

    It 'creates parent directories if missing' {
        $logFile = Join-Path $TestDrive 'sub\dir\deep.log'
        Initialize-Logging -LogPath $logFile
        Test-Path -LiteralPath $logFile | Should -BeTrue
    }

    It '-Attach preserves an externally-created log file' {
        $logFile = Join-Path $TestDrive 'attach.log'
        $sentinel = "[2026-01-01 00:00:00] [INFO ] Shell-managed header"
        Set-Content -LiteralPath $logFile -Value $sentinel -Encoding UTF8
        Initialize-Logging -LogPath $logFile -Attach
        Write-Log 'Module appended line' -Quiet
        $content = Get-Content -LiteralPath $logFile -Raw
        $content | Should -Match 'Shell-managed header'
        $content | Should -Match 'Module appended line'
    }

    It 'treats a whitespace-only LogPath as no log path instead of throwing' {
        { Initialize-Logging -LogPath ' ' } | Should -Not -Throw
        { Write-Log 'after whitespace path' -Quiet } | Should -Not -Throw
    }

    It '-VerboseLogging turns the verbose flag on' {
        $logFile = Join-Path $TestDrive 'verbose.log'
        Initialize-Logging -LogPath $logFile -VerboseLogging
        InModuleScope SuiteCommon { $script:__SuiteVerbose } | Should -BeTrue
        Initialize-Logging -LogPath $logFile
        InModuleScope SuiteCommon { $script:__SuiteVerbose } | Should -BeFalse
    }

    It 'SUITE_VERBOSE env var enables verbose unless holding an off value' {
        $logFile = Join-Path $TestDrive 'envverbose.log'
        try {
            $env:SUITE_VERBOSE = '1'
            Initialize-Logging -LogPath $logFile
            InModuleScope SuiteCommon { $script:__SuiteVerbose } | Should -BeTrue
            $env:SUITE_VERBOSE = 'false'
            Initialize-Logging -LogPath $logFile
            InModuleScope SuiteCommon { $script:__SuiteVerbose } | Should -BeFalse
        }
        finally {
            Remove-Item Env:\SUITE_VERBOSE -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Write-LogErrorRecord' {
    It 'logs exception type, error id, and stack frames' {
        $logFile = Join-Path $TestDrive 'errrec.log'
        Initialize-Logging -LogPath $logFile
        $record = $null
        try { throw [System.InvalidOperationException]::new('deliberate failure') }
        catch { $record = $_ }
        Write-LogErrorRecord -ErrorRecord $record -Context 'unit test' -Level DEBUG
        $content = Get-Content -LiteralPath $logFile -Raw
        $content | Should -Match 'Failure context'
        $content | Should -Match 'System\.InvalidOperationException: deliberate failure'
        $content | Should -Match 'FullyQualifiedErrorId'
        $content | Should -Match 'Stack'
    }
}

# ============================================================================
# Settings
# ============================================================================

Describe 'Read-SuiteSettings' {
    It 'returns defaults when the file does not exist' {
        $s = Read-SuiteSettings -Path (Join-Path $TestDrive 'missing.json') -Defaults @{ DarkMode = $true; SiteCode = '' }
        $s.DarkMode | Should -BeTrue
        $s.SiteCode | Should -Be ''
    }

    It 'overlays file values onto defaults' {
        $p = Join-Path $TestDrive 'prefs.json'
        @{ DarkMode = $false; SiteCode = 'MCM' } | ConvertTo-Json | Set-Content -LiteralPath $p -Encoding UTF8
        $s = Read-SuiteSettings -Path $p -Defaults @{ DarkMode = $true; SiteCode = ''; SMSProvider = '' }
        $s.DarkMode | Should -BeFalse
        $s.SiteCode | Should -Be 'MCM'
        $s.SMSProvider | Should -Be ''
    }

    It 'ignores keys the defaults do not declare' {
        $p = Join-Path $TestDrive 'extra.json'
        @{ DarkMode = $false; Rogue = 'x' } | ConvertTo-Json | Set-Content -LiteralPath $p -Encoding UTF8
        $s = Read-SuiteSettings -Path $p -Defaults @{ DarkMode = $true }
        $s.ContainsKey('Rogue') | Should -BeFalse
    }

    It 'returns defaults unchanged for a corrupt file' {
        $p = Join-Path $TestDrive 'corrupt.json'
        Set-Content -LiteralPath $p -Value '{ not json' -Encoding UTF8
        $s = Read-SuiteSettings -Path $p -Defaults @{ DarkMode = $true; SiteCode = 'ABC' }
        $s.DarkMode | Should -BeTrue
        $s.SiteCode | Should -Be 'ABC'
    }

    It 'decodes BOM-less UTF-8 files correctly' {
        $p = Join-Path $TestDrive 'nobom.json'
        $json = ('{ "SiteCode": "Zo' + [char]0x00EB + '" }')
        [System.IO.File]::WriteAllText($p, $json, [System.Text.UTF8Encoding]::new($false))
        $s = Read-SuiteSettings -Path $p -Defaults @{ SiteCode = '' }
        $s.SiteCode | Should -Be ('Zo' + [char]0x00EB)
    }

    # A hashtable member access with a key of the same name returns the key's
    # value, not the member (.Keys, .Values, .Count).
    It 'reads a setting named <Name>' -ForEach @(
        @{ Name = 'Keys';   Saved = @('a', 'b') }
        @{ Name = 'Values'; Saved = @('c', 'd') }
        @{ Name = 'Count';  Saved = 7 }
    ) {
        $p = Join-Path $TestDrive "reserved-$Name.json"
        $json = @{ $Name = $Saved; Other = 'file' } | ConvertTo-Json
        Set-Content -LiteralPath $p -Value $json -Encoding UTF8
        $defaults = @{ $Name = $null; Other = 'default' }
        $s = Read-SuiteSettings -Path $p -Defaults $defaults
        @($s[$Name]) | Should -Be @($Saved)
        $s['Other'] | Should -Be 'file'
    }

    It 'keeps every default when the defaults declare Keys, Values and Count' {
        $s = Read-SuiteSettings -Path (Join-Path $TestDrive 'missing-reserved.json') -Defaults @{ Keys = 'k'; Values = 'v'; Count = 3; Plain = 'p' }
        $s['Keys']   | Should -Be 'k'
        $s['Values'] | Should -Be 'v'
        $s['Count']  | Should -Be 3
        $s['Plain']  | Should -Be 'p'
    }

    It 'keeps the default for <Name> when the file does not have it' -ForEach @(
        @{ Name = 'Keys';   Default = 'dk' }
        @{ Name = 'Values'; Default = 'dv' }
        @{ Name = 'Count';  Default = 0 }
        @{ Name = 'Length'; Default = 0 }
    ) {
        $p = Join-Path $TestDrive "absent-$Name.json"
        Set-Content -LiteralPath $p -Value '{ "Other": "file" }' -Encoding UTF8
        $s = Read-SuiteSettings -Path $p -Defaults @{ $Name = $Default; Other = 'default' }
        $s[$Name] | Should -Be $Default
    }

    It 'round-trips settings named Keys, Values and Count' {
        $p = Join-Path $TestDrive 'roundtrip-reserved.json'
        $ok = Save-SuiteSettings -Path $p -Settings @{ Keys = @('x', 'y'); Values = 'v'; Count = 2; Plain = 'p' }
        $ok | Should -BeTrue
        $s = Read-SuiteSettings -Path $p -Defaults @{ Keys = @(); Values = ''; Count = 0; Plain = '' }
        @($s['Keys']) | Should -Be @('x', 'y')
        $s['Values']  | Should -Be 'v'
        $s['Count']   | Should -Be 2
        $s['Plain']   | Should -Be 'p'
    }
}

Describe 'Save-SuiteSettings' {
    It 'round-trips through Read-SuiteSettings' {
        $p = Join-Path $TestDrive 'roundtrip.json'
        $ok = Save-SuiteSettings -Path $p -Settings @{ DarkMode = $false; SiteCode = 'MCM'; SMSProvider = 'cm01.contoso.com' }
        $ok | Should -BeTrue
        $s = Read-SuiteSettings -Path $p -Defaults @{ DarkMode = $true; SiteCode = ''; SMSProvider = '' }
        $s.DarkMode | Should -BeFalse
        $s.SMSProvider | Should -Be 'cm01.contoso.com'
    }

    It 'creates a missing parent directory on first save' {
        $p = Join-Path $TestDrive 'fresh\install\dir\prefs.json'
        $ok = Save-SuiteSettings -Path $p -Settings @{ A = 1 }
        $ok | Should -BeTrue
        Test-Path -LiteralPath $p | Should -BeTrue
    }

    It 'returns $false for an unwritable path' {
        # A FILE named like a directory segment makes parent creation fail.
        $blocker = Join-Path $TestDrive 'blocker'
        Set-Content -LiteralPath $blocker -Value 'x' -Encoding Ascii
        $ok = Save-SuiteSettings -Path (Join-Path $blocker 'x.json') -Settings @{ A = 1 }
        $ok | Should -BeFalse
    }

    # The save is atomic: the new text goes to a temp file in the same folder and replaces the old file in one step.
    It 'writes a temp file and leaves the old file whole until the swap' {
        $p = Join-Path $TestDrive 'atomic.json'
        Save-SuiteSettings -Path $p -Settings @{ Old = 'yes' } | Should -BeTrue
        $seen = InModuleScope SuiteCommon -Parameters @{ Target = $p } {
            $script:AtomicTarget = $Target
            Mock Set-Content {
                $script:SeenPath = $LiteralPath
                $script:TargetDuring = [System.IO.File]::ReadAllText($script:AtomicTarget)
                [System.IO.File]::WriteAllText($LiteralPath, [string]$Value)
            }
            $ok = Save-SuiteSettings -Path $Target -Settings @{ New = 'yes' }
            [pscustomobject]@{ Ok = $ok; Path = $script:SeenPath; During = $script:TargetDuring }
        }
        $seen.Ok | Should -BeTrue
        $seen.Path | Should -Not -Be $p
        $seen.During | Should -Match '"Old"'
        $seen.During | Should -Not -Match '"New"'
        (Get-Content -LiteralPath $p -Raw) | Should -Match '"New"'
        @(Get-ChildItem -LiteralPath $TestDrive -Filter 'atomic.json*').Count | Should -Be 1
    }

    It 'keeps the old file and leaves no temp file when the swap fails' {
        $p = Join-Path $TestDrive 'locked.json'
        Save-SuiteSettings -Path $p -Settings @{ Old = 'yes' } | Should -BeTrue
        $stream = [System.IO.File]::Open($p, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
        try { $ok = Save-SuiteSettings -Path $p -Settings @{ New = 'yes' } }
        finally { $stream.Dispose() }
        $ok | Should -BeFalse
        (Get-Content -LiteralPath $p -Raw) | Should -Match '"Old"'
        @(Get-ChildItem -LiteralPath $TestDrive -Filter 'locked.json*').Count | Should -Be 1
    }

    It 'resolves a relative path against the PowerShell location' {
        Push-Location -LiteralPath $TestDrive
        try { $ok = Save-SuiteSettings -Path 'relative.json' -Settings @{ A = 1 } }
        finally { Pop-Location }
        $ok | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $TestDrive 'relative.json') | Should -BeTrue
    }
}

# ============================================================================
# CM connection (mocked)
# ============================================================================

Describe 'Connect-CMSite' {
    BeforeEach {
        Remove-Item Env:\SUITE_CM_PROVIDER -ErrorAction SilentlyContinue
    }

    It 'creates the CMSite PSDrive with -Scope Global when the drive is missing' {
        InModuleScope SuiteCommon {
            Mock Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } } -ParameterFilter { $Name -eq 'ConfigurationManager' }
            Mock Get-PSDrive { $null } -ParameterFilter { $PSProvider -eq 'CMSite' }
            Mock New-PSDrive { [pscustomobject]@{ Name = $Name; Root = $Root } }
            Mock Set-Location { }
            Mock Get-CMSite { [pscustomobject]@{ SiteName = 'Lab Site' } }
            Mock Write-Log { }

            Connect-CMSite -SiteCode 'MCM' -SMSProvider 'cm01.contoso.com' | Should -BeTrue

            Should -Invoke New-PSDrive -Times 1 -Exactly -ParameterFilter {
                $Name -eq 'MCM' -and $PSProvider -eq 'CMSite' -and $Root -eq 'cm01.contoso.com' -and $Scope -eq 'Global'
            }
            Should -Invoke Get-CMSite -Times 1 -Exactly
        }
    }

    It 'binds the provider through the ProviderMachineName alias' {
        InModuleScope SuiteCommon {
            Mock Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } } -ParameterFilter { $Name -eq 'ConfigurationManager' }
            Mock Get-PSDrive { $null } -ParameterFilter { $PSProvider -eq 'CMSite' }
            Mock New-PSDrive { [pscustomobject]@{ Name = $Name; Root = $Root } }
            Mock Set-Location { }
            Mock Get-CMSite { [pscustomobject]@{ SiteName = 'Lab Site' } }
            Mock Write-Log { }

            Connect-CMSite -SiteCode 'MCM' -ProviderMachineName 'cm02.contoso.com' | Should -BeTrue

            Should -Invoke New-PSDrive -Times 1 -Exactly -ParameterFilter { $Root -eq 'cm02.contoso.com' }
        }
    }

    It 'falls back to SUITE_CM_PROVIDER when no provider parameter is given' {
        try {
            $env:SUITE_CM_PROVIDER = 'cm03.contoso.com'
            InModuleScope SuiteCommon {
                Mock Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } } -ParameterFilter { $Name -eq 'ConfigurationManager' }
                Mock Get-PSDrive { $null } -ParameterFilter { $PSProvider -eq 'CMSite' }
                Mock New-PSDrive { [pscustomobject]@{ Name = $Name; Root = $Root } }
                Mock Set-Location { }
                Mock Get-CMSite { [pscustomobject]@{ SiteName = 'Lab Site' } }
                Mock Write-Log { }

                Connect-CMSite -SiteCode 'MCM' | Should -BeTrue

                Should -Invoke New-PSDrive -Times 1 -Exactly -ParameterFilter { $Root -eq 'cm03.contoso.com' }
            }
        }
        finally {
            Remove-Item Env:\SUITE_CM_PROVIDER -ErrorAction SilentlyContinue
        }
    }

    It 'fails clearly when no drive exists and no provider can be resolved' {
        InModuleScope SuiteCommon {
            Mock Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } } -ParameterFilter { $Name -eq 'ConfigurationManager' }
            Mock Get-PSDrive { $null } -ParameterFilter { $PSProvider -eq 'CMSite' }
            Mock New-PSDrive { throw 'should not be called' }
            Mock Set-Location { }
            Mock Get-CMSite { }
            Mock Write-Log { }

            Connect-CMSite -SiteCode 'MCM' | Should -BeFalse

            Should -Invoke New-PSDrive -Times 0 -Exactly
        }
    }

    It 'rebinds an existing drive whose root differs from the requested provider' {
        InModuleScope SuiteCommon {
            Mock Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } } -ParameterFilter { $Name -eq 'ConfigurationManager' }
            Mock Get-PSDrive { [pscustomobject]@{ Name = 'MCM'; Root = 'oldprov.contoso.com' } } -ParameterFilter { $PSProvider -eq 'CMSite' }
            Mock Remove-PSDrive { }
            Mock New-PSDrive { [pscustomobject]@{ Name = $Name; Root = $Root } }
            Mock Set-Location { }
            Mock Get-CMSite { [pscustomobject]@{ SiteName = 'Lab Site' } }
            Mock Write-Log { }

            Connect-CMSite -SiteCode 'MCM' -SMSProvider 'newprov.contoso.com' | Should -BeTrue

            Should -Invoke Remove-PSDrive -Times 1 -Exactly
            Should -Invoke New-PSDrive -Times 1 -Exactly -ParameterFilter { $Root -eq 'newprov.contoso.com' -and $Scope -eq 'Global' }
            # Steps off the drive before removing it - the drive you are
            # located in cannot be removed.
            Should -Invoke Set-Location -ParameterFilter { $LiteralPath -eq "$env:SystemDrive\" }
        }
    }

    It 'keeps an existing matching drive without rebinding' {
        InModuleScope SuiteCommon {
            Mock Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } } -ParameterFilter { $Name -eq 'ConfigurationManager' }
            Mock Get-PSDrive { [pscustomobject]@{ Name = 'MCM'; Root = 'prov.contoso.com' } } -ParameterFilter { $PSProvider -eq 'CMSite' }
            Mock Remove-PSDrive { throw 'must not be called' }
            Mock New-PSDrive { throw 'must not be called' }
            Mock Set-Location { }
            Mock Get-CMSite { [pscustomobject]@{ SiteName = 'Lab Site' } }
            Mock Write-Log { }

            Connect-CMSite -SiteCode 'MCM' -SMSProvider 'prov.contoso.com' | Should -BeTrue

            Should -Invoke Remove-PSDrive -Times 0 -Exactly
            Should -Invoke New-PSDrive -Times 0 -Exactly
        }
    }

    It 'keeps the drive <Root> for the provider <Provider>' -ForEach @(
        @{ Root = 'CM01'; Provider = 'cm01.contoso.com'; Lookups = 1 }
        @{ Root = 'cm01.contoso.com'; Provider = 'CM01'; Lookups = 1 }
        @{ Root = 'CM01.contoso.com\'; Provider = 'cm01.CONTOSO.com'; Lookups = 0 }
    ) {
        InModuleScope SuiteCommon -Parameters @{ Root = $Root; Provider = $Provider; Lookups = $Lookups } {
            param($Root, $Provider, $Lookups)
            $script:__root = $Root
            Mock Resolve-SuiteHostName { 'cm01.contoso.com' }
            Mock Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } } -ParameterFilter { $Name -eq 'ConfigurationManager' }
            Mock Get-PSDrive { [pscustomobject]@{ Name = 'MCM'; Root = $script:__root; Connection = [pscustomobject]@{ NamedValueDictionary = @{ ProviderMachineName = 'CM01.contoso.com' } } } } -ParameterFilter { $PSProvider -eq 'CMSite' }
            Mock Remove-PSDrive { }
            Mock New-PSDrive { }
            Mock Set-Location { }
            Mock Write-Log { }

            Connect-CMSite -SiteCode 'MCM' -SMSProvider $Provider -SkipSiteVerification | Should -BeTrue

            Should -Invoke Remove-PSDrive -Times 0 -Exactly
            Should -Invoke New-PSDrive -Times 0 -Exactly
            Should -Invoke Resolve-SuiteHostName -Times $Lookups -Exactly
            (Get-CMConnectionInfo).SMSProvider | Should -Be $Provider
            Disconnect-CMSite
        }
    }

    It 'replaces the drive <Root> for <Provider> when its connection is to <Connected>' -ForEach @(
        @{ Root = 'cm01'; Provider = 'cm01.contoso.com'; Connected = 'cm01.fabrikam.com' }
        @{ Root = 'cm01.contoso.com'; Provider = 'cm01'; Connected = '' }
    ) {
        InModuleScope SuiteCommon -Parameters @{ Root = $Root; Provider = $Provider; Connected = $Connected } {
            param($Root, $Provider, $Connected)
            $script:__root = $Root
            $script:__connected = $Connected
            Mock Resolve-SuiteHostName { 'cm01.contoso.com' }
            Mock Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } } -ParameterFilter { $Name -eq 'ConfigurationManager' }
            Mock Get-PSDrive {
                if ($script:__connected) { [pscustomobject]@{ Name = 'MCM'; Root = $script:__root; Connection = [pscustomobject]@{ NamedValueDictionary = @{ ProviderMachineName = $script:__connected } } } }
                else { [pscustomobject]@{ Name = 'MCM'; Root = $script:__root } }
            } -ParameterFilter { $PSProvider -eq 'CMSite' }
            Mock Remove-PSDrive { }
            Mock New-PSDrive { }
            Mock Set-Location { }
            Mock Write-Log { }

            Connect-CMSite -SiteCode 'MCM' -SMSProvider $Provider -SkipSiteVerification | Should -BeTrue

            Should -Invoke Remove-PSDrive -Times 1 -Exactly
            Should -Invoke New-PSDrive -Times 1 -Exactly -ParameterFilter { $Root -eq $Provider }
            Disconnect-CMSite
        }
    }

    It 'connects: <Result> when the connection is to site <Site>' -ForEach @(
        @{ Site = 'MCM'; Result = $true }
        @{ Site = 'CAS'; Result = $false }
    ) {
        InModuleScope SuiteCommon -Parameters @{ Site = $Site; Result = $Result } {
            param($Site, $Result)
            $script:__site = $Site
            Mock Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } } -ParameterFilter { $Name -eq 'ConfigurationManager' }
            Mock Get-PSDrive { $null } -ParameterFilter { $PSProvider -eq 'CMSite' }
            Mock New-PSDrive { }
            Mock Set-Location { }
            Mock Get-CMSite { [pscustomobject]@{ SiteName = 'Lab Site' } }
            Mock Invoke-CMWmiQuery { [pscustomobject]@{ ThisSiteCode = $script:__site } }
            Mock Write-Log { }

            Connect-CMSite -SiteCode 'MCM' -SMSProvider 'cm01.contoso.com' | Should -Be $Result

            if (-not $Result) { Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Level -eq 'ERROR' -and $Message -like '*MCM*site CAS*' } }
            Disconnect-CMSite
        }
    }

    It 'refuses the site code <Code> before it looks for a drive' -ForEach @(
        @{ Code = 'MC*' }
        @{ Code = 'M?M' }
        @{ Code = 'MCM1' }
    ) {
        InModuleScope SuiteCommon -Parameters @{ Code = $Code } {
            param($Code)
            Mock Get-PSDrive { }
            Mock Remove-PSDrive { }
            Mock Write-Log { }

            Connect-CMSite -SiteCode $Code -SMSProvider 'cm01.contoso.com' | Should -BeFalse

            Should -Invoke Get-PSDrive -Times 0 -Exactly
            Should -Invoke Remove-PSDrive -Times 0 -Exactly
        }
    }

    It 'replaces the drive <Root> for the provider <Provider> when DNS gives <Resolved>' -ForEach @(
        @{ Root = 'cm01.fabrikam.com'; Provider = 'cm01'; Resolved = 'cm01.contoso.com' }
        @{ Root = 'cm01'; Provider = 'cm01.fabrikam.com'; Resolved = 'cm01.contoso.com' }
        @{ Root = 'cm01.contoso.com'; Provider = 'cm01'; Resolved = $null }
    ) {
        InModuleScope SuiteCommon -Parameters @{ Root = $Root; Provider = $Provider; Resolved = $Resolved } {
            param($Root, $Provider, $Resolved)
            $script:__root = $Root
            $script:__resolved = $Resolved
            Mock Resolve-SuiteHostName { $script:__resolved }
            Mock Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } } -ParameterFilter { $Name -eq 'ConfigurationManager' }
            Mock Get-PSDrive { [pscustomobject]@{ Name = 'MCM'; Root = $script:__root } } -ParameterFilter { $PSProvider -eq 'CMSite' }
            Mock Remove-PSDrive { }
            Mock New-PSDrive { }
            Mock Set-Location { }
            Mock Write-Log { }

            Connect-CMSite -SiteCode 'MCM' -SMSProvider $Provider -SkipSiteVerification | Should -BeTrue

            Should -Invoke Resolve-SuiteHostName -Times 1 -Exactly -ParameterFilter { $Name -eq 'cm01' }
            Should -Invoke Remove-PSDrive -Times 1 -Exactly
            Should -Invoke New-PSDrive -Times 1 -Exactly -ParameterFilter { $Root -eq $Provider }
            Disconnect-CMSite
        }
    }

    It 'resolves a computer name through DNS and answers null for a name that does not resolve' {
        InModuleScope SuiteCommon {
            Resolve-SuiteHostName -Name 'localhost' | Should -Not -BeNullOrEmpty
            Resolve-SuiteHostName -Name 'no-such-host.invalid' | Should -BeNullOrEmpty
        }
    }

    It 'names the server of the drive in the connect line when no provider is configured' {
        Remove-Item Env:\SUITE_CM_PROVIDER -ErrorAction SilentlyContinue
        InModuleScope SuiteCommon {
            Mock Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } } -ParameterFilter { $Name -eq 'ConfigurationManager' }
            Mock Get-PSDrive { [pscustomobject]@{ Name = 'MCM'; Root = 'cm02.contoso.com' } } -ParameterFilter { $PSProvider -eq 'CMSite' }
            Mock Set-Location { }
            Mock Write-Log { }

            Connect-CMSite -SiteCode 'MCM' -SkipSiteVerification | Should -BeTrue

            Should -Invoke Write-Log -ParameterFilter { $Message -eq 'Connected to ConfigMgr site: MCM on cm02.contoso.com' } -Times 1 -Exactly
            Disconnect-CMSite
        }
    }

    It 'names the server of the drive in the connect line after the site verification' {
        Remove-Item Env:\SUITE_CM_PROVIDER -ErrorAction SilentlyContinue
        InModuleScope SuiteCommon {
            function script:Get-CMSite { param($SiteCode) $null = $SiteCode; [pscustomobject]@{ SiteName = 'Primary' } }
            try {
                Mock Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } } -ParameterFilter { $Name -eq 'ConfigurationManager' }
                Mock Get-PSDrive { [pscustomobject]@{ Name = 'MCM'; Root = 'cm02.contoso.com' } } -ParameterFilter { $PSProvider -eq 'CMSite' }
                Mock Set-Location { }
                Mock Write-Log { }

                Connect-CMSite -SiteCode 'MCM' | Should -BeTrue

                Should -Invoke Write-Log -ParameterFilter { $Message -eq 'Connected to site MCM (Primary) on cm02.contoso.com' } -Times 1 -Exactly
                Disconnect-CMSite
            }
            finally { Remove-Item -LiteralPath 'function:\Get-CMSite' -ErrorAction SilentlyContinue }
        }
    }

    It 'replaces the drive <Root> of another host than <Provider>' -ForEach @(
        @{ Root = 'cm02'; Provider = 'cm01.contoso.com' }
        @{ Root = 'cm01.fabrikam.com'; Provider = 'cm01.contoso.com' }
        @{ Root = 'cm010'; Provider = 'cm01.contoso.com' }
    ) {
        InModuleScope SuiteCommon -Parameters @{ Root = $Root; Provider = $Provider } {
            param($Root, $Provider)
            $script:__root = $Root
            Mock Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } } -ParameterFilter { $Name -eq 'ConfigurationManager' }
            Mock Get-PSDrive { [pscustomobject]@{ Name = 'MCM'; Root = $script:__root } } -ParameterFilter { $PSProvider -eq 'CMSite' }
            Mock Remove-PSDrive { }
            Mock New-PSDrive { }
            Mock Set-Location { }
            Mock Write-Log { }

            Connect-CMSite -SiteCode 'MCM' -SMSProvider $Provider -SkipSiteVerification | Should -BeTrue

            Should -Invoke Remove-PSDrive -Times 1 -Exactly
            Should -Invoke New-PSDrive -Times 1 -Exactly -ParameterFilter { $Root -eq $Provider }
            Disconnect-CMSite
        }
    }

    It 'rebuilds a stale drive whose Set-Location fails, reusing its root' {
        InModuleScope SuiteCommon {
            $script:__slCalls = 0
            Mock Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } } -ParameterFilter { $Name -eq 'ConfigurationManager' }
            Mock Get-PSDrive { [pscustomobject]@{ Name = 'MCM'; Root = 'oldprov.contoso.com' } } -ParameterFilter { $PSProvider -eq 'CMSite' }
            Mock Remove-PSDrive { }
            Mock New-PSDrive { [pscustomobject]@{ Name = $Name; Root = $Root } }
            Mock Set-Location {
                $script:__slCalls++
                if ($script:__slCalls -eq 1) { throw 'provider connection lost' }
            }
            Mock Get-CMSite { [pscustomobject]@{ SiteName = 'Lab Site' } }
            Mock Write-Log { }

            Connect-CMSite -SiteCode 'MCM' | Should -BeTrue

            Should -Invoke Remove-PSDrive -Times 1 -Exactly
            Should -Invoke New-PSDrive -Times 1 -Exactly -ParameterFilter { $Root -eq 'oldprov.contoso.com' -and $Scope -eq 'Global' }
        }
    }

    It 'returns $false when site verification fails' {
        InModuleScope SuiteCommon {
            Mock Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } } -ParameterFilter { $Name -eq 'ConfigurationManager' }
            Mock Get-PSDrive { $null } -ParameterFilter { $PSProvider -eq 'CMSite' }
            Mock New-PSDrive { [pscustomobject]@{ Name = $Name; Root = $Root } }
            Mock Set-Location { }
            Mock Get-CMSite { throw 'no such site' }
            Mock Write-Log { }

            Connect-CMSite -SiteCode 'MCM' -SMSProvider 'cm01.contoso.com' | Should -BeFalse
        }
    }

    It '-SkipSiteVerification skips the Get-CMSite round-trip' {
        InModuleScope SuiteCommon {
            Mock Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } } -ParameterFilter { $Name -eq 'ConfigurationManager' }
            Mock Get-PSDrive { $null } -ParameterFilter { $PSProvider -eq 'CMSite' }
            Mock New-PSDrive { [pscustomobject]@{ Name = $Name; Root = $Root } }
            Mock Set-Location { }
            Mock Get-CMSite { throw 'must not be reached' }
            Mock Write-Log { }

            Connect-CMSite -SiteCode 'MCM' -SMSProvider 'cm01.contoso.com' -SkipSiteVerification | Should -BeTrue

            Should -Invoke Get-CMSite -Times 0 -Exactly
        }
    }
}

Describe 'Connect-CMSite and the import of the console module' {
    # A stand-in in the module scope answers as the import of the console module does for a second saved connection of one
    # site: an error of the import command, which ends the import only under -ErrorAction Stop.
    BeforeAll {
        $script:ModuleFile = Join-Path $TestDrive 'ConfigurationManager.psd1'
        Set-Content -LiteralPath $script:ModuleFile -Encoding Ascii -Value '@{ }'
    }
    BeforeEach {
        Remove-Item Env:\SUITE_CM_PROVIDER -ErrorAction SilentlyContinue
        InModuleScope SuiteCommon {
            function script:Import-Module {
                [CmdletBinding()]
                param([Parameter(Position = 0)]$Name, [switch]$Force, [switch]$DisableNameChecking, [switch]$Global)
                $null = $Name, $Force, $DisableNameChecking, $Global
                $fault = New-Object System.InvalidOperationException("A drive with the name 'ZZQ' already exists.")
                $PSCmdlet.WriteError((New-Object System.Management.Automation.ErrorRecord($fault, 'DriveAlreadyExists', 'ResourceExists', $null)))
            }
            Mock Get-Module { } -ParameterFilter { $Name -eq 'ConfigurationManager' }
            Mock Get-PSDrive { [pscustomobject]@{ Name = 'ZZQ'; Root = 'cm01.contoso.com' } } -ParameterFilter { $PSProvider -eq 'CMSite' }
            Mock New-PSDrive { throw 'must not be called' }
            Mock Set-Location { }
            Mock Write-Log { }
        }
    }
    AfterEach {
        InModuleScope SuiteCommon {
            Remove-Item -LiteralPath 'function:\Import-Module' -ErrorAction SilentlyContinue
            Mock Write-Log { }
            Disconnect-CMSite
        }
    }

    It 'connects when the import reports a drive that exists already, also under the Stop preference' {
        InModuleScope SuiteCommon -Parameters @{ Path = $script:ModuleFile } {
            param($Path)
            $ErrorActionPreference = 'Stop'
            Mock Get-Command { 'loaded' } -ParameterFilter { $Name -eq 'Get-CMSite' }

            Connect-CMSite -SiteCode 'ZZQ' -SMSProvider 'cm01.contoso.com' -CMModulePath $Path -SkipSiteVerification | Should -BeTrue

            Should -Invoke Write-Log -ParameterFilter { $Level -eq 'WARN' -and $Message -match "already exists.*The drive ZZQ: points at 'cm01\.contoso\.com'\." } -Times 1 -Exactly
        }
    }

    It 'fails and names the import error when the import gives no cmdlets' {
        InModuleScope SuiteCommon -Parameters @{ Path = $script:ModuleFile } {
            param($Path)
            Mock Get-Command { } -ParameterFilter { $Name -eq 'Get-CMSite' }

            Connect-CMSite -SiteCode 'ZZQ' -SMSProvider 'cm01.contoso.com' -CMModulePath $Path -SkipSiteVerification | Should -BeFalse

            Should -Invoke Write-Log -ParameterFilter { $Level -eq 'ERROR' -and $Message -match 'already exists' } -Times 1 -Exactly
            Should -Invoke Set-Location -Times 0 -Exactly
        }
    }
}

Describe 'Get-CMConnectionInfo / Disconnect-CMSite' {
    It 'records the connection after Connect-CMSite and clears it on Disconnect' {
        InModuleScope SuiteCommon {
            Mock Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } } -ParameterFilter { $Name -eq 'ConfigurationManager' }
            Mock Get-PSDrive { $null } -ParameterFilter { $PSProvider -eq 'CMSite' }
            Mock New-PSDrive { [pscustomobject]@{ Name = $Name; Root = $Root } }
            Mock Set-Location { }
            Mock Get-CMSite { [pscustomobject]@{ SiteName = 'Lab Site' } }
            Mock Write-Log { }

            [void](Connect-CMSite -SiteCode 'MCM' -SMSProvider 'cm01.contoso.com')
            $info = Get-CMConnectionInfo
            $info | Should -Not -BeNullOrEmpty
            $info.SiteCode | Should -Be 'MCM'
            $info.SMSProvider | Should -Be 'cm01.contoso.com'
            $info.ConnectedAt | Should -Not -BeNullOrEmpty

            Disconnect-CMSite
            Get-CMConnectionInfo | Should -BeNullOrEmpty
        }
    }
}

Describe 'Test-CMConnection' {
    It 'is $false when nothing is connected' {
        InModuleScope SuiteCommon {
            Mock Write-Log { }
            Disconnect-CMSite
            Test-CMConnection | Should -BeFalse
        }
    }
}

Describe 'Get-SuiteCommonVersion' {
    It 'reports the manifest ModuleVersion' {
        Get-SuiteCommonVersion | Should -Be ([string](Import-PowerShellDataFile (Join-Path (Split-Path $PSScriptRoot -Parent) 'SuiteCommon\SuiteCommon.psd1')).ModuleVersion)
    }
}
