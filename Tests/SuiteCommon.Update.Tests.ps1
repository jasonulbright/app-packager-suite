#Requires -Modules Pester

<#
.SYNOPSIS
    Pester 5.x tests for the suite update check and self-update in SuiteCommon.

.DESCRIPTION
    The release lookup, the download and the signature check are mocked
    inside the module; the cache is redirected into the test drive. No
    network, no installer run.
#>

BeforeAll {
    Import-Module "$PSScriptRoot\..\SuiteCommon\SuiteCommon.psd1" -Force -DisableNameChecking
    $script:OrigLocalAppData = $env:LOCALAPPDATA
    $env:LOCALAPPDATA = Join-Path $TestDrive 'LocalAppData'
    New-Item -ItemType Directory -Path $env:LOCALAPPDATA -Force | Out-Null

    # Records a file as verified by Get-SuiteUpdateDownload, the way that function does. Returns the SHA-256 in lower case.
    function Register-VerifiedInstaller {
        param([string]$Path)
        $hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
        InModuleScope SuiteCommon -Parameters @{ P = $Path; H = $hash } { param($P, $H) (Get-SuiteUpdateVerifiedTable)[$P] = $H }
        return $hash
    }
}

AfterAll {
    $env:LOCALAPPDATA = $script:OrigLocalAppData
}

Describe 'Get-SuiteInstallInfo' {
    It 'finds the manifest in the folder or one level up' {
        $root = Join-Path $TestDrive 'suite-root'
        New-Item -ItemType Directory -Path (Join-Path $root 'app-packager') -Force | Out-Null
        '{ "suite": "AppPackager Suite", "version": "2026.10.11.0051" }' | Set-Content -LiteralPath (Join-Path $root 'suite-manifest.json') -Encoding ASCII
        $info = Get-SuiteInstallInfo -Path (Join-Path $root 'app-packager')
        $info.Installed | Should -BeTrue
        $info.Version | Should -Be '2026.10.11.0051'
        $info.Root | Should -Be $root
        (Get-SuiteInstallInfo -Path $root).Installed | Should -BeTrue
    }

    It 'reports a plain checkout as not installed' {
        $dir = Join-Path $TestDrive 'checkout\tool'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        (Get-SuiteInstallInfo -Path $dir).Installed | Should -BeFalse
    }
}

Describe 'Version helpers' {
    It 'reads the suite version from a release tag' {
        ConvertFrom-SuiteReleaseTag 'v2026.10.11.0051' | Should -Be '2026.10.11.0051'
        ConvertFrom-SuiteReleaseTag '2026.10.11.0051' | Should -Be '2026.10.11.0051'
        ConvertFrom-SuiteReleaseTag 'v1.2.3' | Should -Be ''
        ConvertFrom-SuiteReleaseTag '' | Should -Be ''
    }

    It 'compares build numbers with and without zero padding' {
        Compare-SuiteVersion '2026.10.11.0050' '2026.10.11.0051' | Should -Be -1
        Compare-SuiteVersion '2026.10.11.0051' '2026.10.11.0051' | Should -Be 0
        Compare-SuiteVersion '2026.10.11.51' '2026.10.11.0051' | Should -Be 0
        Compare-SuiteVersion '2026.10.12.0001' '2026.10.11.0099' | Should -Be 1
        Compare-SuiteVersion '' '2026.10.11.0051' | Should -Be -1
    }

    It 'treats a missing or old check as due' {
        Test-SuiteUpdateDue -LastCheckUtc '' | Should -BeTrue
        Test-SuiteUpdateDue -LastCheckUtc 'not a date' | Should -BeTrue
        Test-SuiteUpdateDue -LastCheckUtc ((Get-Date).ToUniversalTime().AddHours(-25).ToString('o')) | Should -BeTrue
        Test-SuiteUpdateDue -LastCheckUtc ((Get-Date).ToUniversalTime().AddHours(-1).ToString('o')) | Should -BeFalse
    }
}

Describe 'Get-SuiteUpdateState' {
    BeforeEach {
        $cache = Get-SuiteUpdateCachePath
        if (Test-Path -LiteralPath $cache) { Remove-Item -LiteralPath $cache -Force }
        $script:Lookups = 0
        Mock -ModuleName SuiteCommon Get-SuiteLatestRelease {
            $script:Lookups++
            [pscustomobject]@{ Tag = 'v2026.10.11.0051'; Version = '2026.10.11.0051'; Url = 'https://github.com/jasonulbright/app-packager-suite/releases/tag/v2026.10.11.0051' }
        }
    }

    It 'looks the release up, caches it, and reports an update' {
        $s = Get-SuiteUpdateState -InstalledVersion '2026.10.11.0050'
        $s.Available | Should -BeTrue
        $s.Latest | Should -Be '2026.10.11.0051'
        $s.Checked | Should -BeTrue
        $s.ReleaseUrl | Should -Match 'v2026\.10\.11\.0051$'
        $script:Lookups | Should -Be 1
        (Read-SuiteUpdateCache).LatestVersion | Should -Be '2026.10.11.0051'
    }

    It 'serves the second call from the cache' {
        $null = Get-SuiteUpdateState -InstalledVersion '2026.10.11.0050'
        $s = Get-SuiteUpdateState -InstalledVersion '2026.10.11.0051'
        $s.Checked | Should -BeFalse
        $s.Available | Should -BeFalse
        $script:Lookups | Should -Be 1
    }

    It 'looks up again with -Force' {
        $null = Get-SuiteUpdateState -InstalledVersion '2026.10.11.0050'
        $null = Get-SuiteUpdateState -InstalledVersion '2026.10.11.0050' -Force
        $script:Lookups | Should -Be 2
    }

    It 'keeps the cached answer and reports the error when the lookup fails' {
        $null = Get-SuiteUpdateState -InstalledVersion '2026.10.11.0050'
        Mock -ModuleName SuiteCommon Get-SuiteLatestRelease { throw 'Download failed (curl exit 7)' }
        $s = Get-SuiteUpdateState -InstalledVersion '2026.10.11.0050' -Force
        $s.Error | Should -Match 'curl exit 7'
        $s.Latest | Should -Be '2026.10.11.0051'
        $s.Available | Should -BeTrue
        $s.Checked | Should -BeFalse
    }

    It 'does not report an update without an installed version' {
        $s = Get-SuiteUpdateState -InstalledVersion ''
        $s.Latest | Should -Be '2026.10.11.0051'
        $s.Available | Should -BeFalse
    }
}

Describe 'Get-SuiteUpdateDownload' {
    BeforeEach {
        $script:Folder = Join-Path $TestDrive ('dl-' + [guid]::NewGuid().ToString('N'))
        $script:Payload = 'installer bytes ' + [guid]::NewGuid().ToString('N')
        $script:Subject = 'CN=Jason Ulbright, O=Jason Ulbright, L=Apex, S=nc, C=US'
        $script:SigStatus = 'Valid'
        $script:Stamp = [pscustomobject]@{ Subject = 'CN=Test Time Stamping Authority' }
        $script:Pin = InModuleScope SuiteCommon { $script:SuiteUpdateIssuerPins[0] }
        $script:ChainHashes = @(('A' * 64), $script:Pin)
        $script:ChainFlags = @()
        $script:Cancels = @()
        Mock -ModuleName SuiteCommon Invoke-SuiteHttpGet {
            $script:Cancels += , $CancelState
            if ($Url -like '*/checksums.txt') {
                $exe = Join-Path (Split-Path -Parent $OutFile) 'SuiteSetup-2026.10.11.0051.exe'
                $hash = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant()
                if ($script:BadHash) { $hash = ('0' * 64) }
                Set-Content -LiteralPath $OutFile -Value ($hash + '  SuiteSetup-2026.10.11.0051.exe') -Encoding ASCII
                return $OutFile
            }
            Set-Content -LiteralPath $OutFile -Value $script:Payload -Encoding ASCII
            return $OutFile
        }
        Mock -ModuleName SuiteCommon Get-AuthenticodeSignature {
            [pscustomobject]@{ Status = $script:SigStatus; SignerCertificate = [pscustomobject]@{ Subject = $script:Subject }; TimeStamperCertificate = $script:Stamp }
        }
        Mock -ModuleName SuiteCommon Get-SuiteCertificateChainHash { $script:ChainHashes }
        Mock -ModuleName SuiteCommon Get-SuiteCertificateChainStatus { $script:ChainFlags }
        $script:BadHash = $false
    }

    It 'returns the installer when the hash and the signer match' {
        $exe = Get-SuiteUpdateDownload -Version '2026.10.11.0051' -Folder $script:Folder
        $exe | Should -Be (Join-Path $script:Folder 'SuiteSetup-2026.10.11.0051.exe')
        Test-Path -LiteralPath $exe | Should -BeTrue
        Should -Invoke -ModuleName SuiteCommon Invoke-SuiteHttpGet -Times 2 -Exactly
    }

    It 'asks the release asset host for the versioned installer' {
        $script:Urls = @()
        Mock -ModuleName SuiteCommon Invoke-SuiteHttpGet {
            $script:Urls += $Url
            if ($Url -like '*/checksums.txt') {
                $exe = Join-Path (Split-Path -Parent $OutFile) 'SuiteSetup-2026.10.11.0051.exe'
                $hash = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant()
                Set-Content -LiteralPath $OutFile -Value ($hash + '  SuiteSetup-2026.10.11.0051.exe') -Encoding ASCII
                return $OutFile
            }
            Set-Content -LiteralPath $OutFile -Value 'x' -Encoding ASCII
            return $OutFile
        }
        $null = Get-SuiteUpdateDownload -Version '2026.10.11.0051' -Folder $script:Folder
        $script:Urls[0] | Should -Be 'https://github.com/jasonulbright/app-packager-suite/releases/download/v2026.10.11.0051/SuiteSetup-2026.10.11.0051.exe'
        $script:Urls[1] | Should -Be 'https://github.com/jasonulbright/app-packager-suite/releases/download/v2026.10.11.0051/checksums.txt'
    }

    It 'rejects a hash mismatch and deletes the file' {
        $script:BadHash = $true
        { Get-SuiteUpdateDownload -Version '2026.10.11.0051' -Folder $script:Folder } | Should -Throw '*SHA256 mismatch*'
        Test-Path -LiteralPath (Join-Path $script:Folder 'SuiteSetup-2026.10.11.0051.exe') | Should -BeFalse
    }

    It 'rejects an invalid signature' {
        $script:SigStatus = 'NotSigned'
        { Get-SuiteUpdateDownload -Version '2026.10.11.0051' -Folder $script:Folder } | Should -Throw '*NotSigned*'
        Test-Path -LiteralPath (Join-Path $script:Folder 'SuiteSetup-2026.10.11.0051.exe') | Should -BeFalse
    }

    It 'rejects another signer' {
        $script:Subject = 'CN=Someone Else, O=Someone Else, C=US'
        { Get-SuiteUpdateDownload -Version '2026.10.11.0051' -Folder $script:Folder } | Should -Throw '*Signer of*'
    }

    It 'rejects a signature that has no timestamp' {
        $script:Stamp = $null
        { Get-SuiteUpdateDownload -Version '2026.10.11.0051' -Folder $script:Folder } | Should -Throw '*timestamp*'
        Test-Path -LiteralPath (Join-Path $script:Folder 'SuiteSetup-2026.10.11.0051.exe') | Should -BeFalse
    }

    It 'rejects a certificate with the right name that no pinned authority issued' {
        $script:ChainHashes = @(('A' * 64), ('B' * 64))
        { Get-SuiteUpdateDownload -Version '2026.10.11.0051' -Folder $script:Folder } | Should -Throw '*not issued by*'
        Test-Path -LiteralPath (Join-Path $script:Folder 'SuiteSetup-2026.10.11.0051.exe') | Should -BeFalse
    }

    It 'accepts a chain that holds any one of the pinned authorities' {
        $second = InModuleScope SuiteCommon { $script:SuiteUpdateIssuerPins[-1] }
        $script:ChainHashes = @(('A' * 64), $second)
        { Get-SuiteUpdateDownload -Version '2026.10.11.0051' -Folder $script:Folder } | Should -Not -Throw
    }

    It 'rejects a revoked certificate' {
        $script:ChainFlags = @([System.Security.Cryptography.X509Certificates.X509ChainStatusFlags]::Revoked)
        { Get-SuiteUpdateDownload -Version '2026.10.11.0051' -Folder $script:Folder } | Should -Throw '*revoked*'
        Test-Path -LiteralPath (Join-Path $script:Folder 'SuiteSetup-2026.10.11.0051.exe') | Should -BeFalse
    }

    It 'does not stop for a revocation server that did not answer' {
        $script:ChainFlags = @([System.Security.Cryptography.X509Certificates.X509ChainStatusFlags]::RevocationStatusUnknown, [System.Security.Cryptography.X509Certificates.X509ChainStatusFlags]::OfflineRevocation, [System.Security.Cryptography.X509Certificates.X509ChainStatusFlags]::NotTimeValid)
        { Get-SuiteUpdateDownload -Version '2026.10.11.0051' -Folder $script:Folder } | Should -Not -Throw
    }

    It 'refuses a version that is not a suite version, before any download' {
        foreach ($bad in '..\..\evil', '2026.10.11', '2026.10.11.0051\x', '2026.10.11.0051 ', 'v2026.10.11.0051', '') {
            { Get-SuiteUpdateDownload -Version $bad -Folder $script:Folder } | Should -Throw '*not a suite version*'
        }
        Should -Invoke -ModuleName SuiteCommon Invoke-SuiteHttpGet -Times 0 -Exactly
    }

    It 'gives the cancel state to both downloads' {
        $state = [hashtable]::Synchronized(@{ Cancel = $false })
        $null = Get-SuiteUpdateDownload -Version '2026.10.11.0051' -Folder $script:Folder -CancelState $state
        @($script:Cancels).Count | Should -Be 2
        foreach ($c in $script:Cancels) { [object]::ReferenceEquals($c, $state) | Should -BeTrue }
    }

    It 'removes what it wrote when the download is cancelled' {
        Mock -ModuleName SuiteCommon Invoke-SuiteHttpGet {
            Set-Content -LiteralPath $OutFile -Value 'partial' -Encoding ASCII
            throw (New-Object System.OperationCanceledException('Download cancelled.'))
        }
        { Get-SuiteUpdateDownload -Version '2026.10.11.0051' -Folder $script:Folder } | Should -Throw '*cancelled*'
        @(Get-ChildItem -LiteralPath $script:Folder -File -ErrorAction SilentlyContinue).Count | Should -Be 0
    }

    It 'downloads into the per-user update folder and not into the shared temp folder' {
        $exe = Get-SuiteUpdateDownload -Version '2026.10.11.0051'
        $root = Join-Path (Join-Path $env:LOCALAPPDATA 'AppPackagerSuite') 'update'
        $exe | Should -BeLike ($root + '\*\SuiteSetup-2026.10.11.0051.exe')
    }

    It 'records the SHA-256 of the verified file for the start of the installer' {
        $exe = Get-SuiteUpdateDownload -Version '2026.10.11.0051' -Folder $script:Folder
        $recorded = InModuleScope SuiteCommon -Parameters @{ P = $exe } { param($P) [string](Get-SuiteUpdateVerifiedTable)[$P] }
        $recorded | Should -Be (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant()
    }
}

Describe 'The update version in the cache' {
    It 'is ignored when it is not a suite version' {
        $path = Get-SuiteUpdateCachePath
        New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
        Set-Content -LiteralPath $path -Encoding ASCII -Value '{ "LastCheckUtc": "2999-01-01T00:00:00.0000000Z", "LatestVersion": "..\\..\\evil", "ReleaseUrl": "https://x" }'
        $s = Get-SuiteUpdateState -InstalledVersion '2026.10.11.0050'
        $s.Latest | Should -Be ''
        $s.Available | Should -BeFalse
    }
}

Describe 'The real signer chain' {
    BeforeAll {
        $script:Cmd = Join-Path $env:SystemRoot 'System32\cmd.exe'
        $script:Cert = (Get-AuthenticodeSignature -LiteralPath $script:Cmd).SignerCertificate
    }

    It 'lists the SHA-256 of every certificate of the chain, leaf first' {
        $hashes = @(InModuleScope SuiteCommon -Parameters @{ C = $script:Cert } { param($C) Get-SuiteCertificateChainHash -Certificate $C })
        $hashes.Count | Should -BeGreaterThan 1
        foreach ($h in $hashes) { $h | Should -Match '^[0-9A-F]{64}$' }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { $leaf = [BitConverter]::ToString($sha.ComputeHash($script:Cert.RawData)).Replace('-', '') } finally { $sha.Dispose() }
        $hashes[0] | Should -Be $leaf
    }

    It 'refuses a Microsoft signer, because no pinned authority issued it' {
        { InModuleScope SuiteCommon -Parameters @{ C = $script:Cert } { param($C) Assert-SuiteSignerPinned -Certificate $C -Name 'x.exe' } } | Should -Throw '*not issued by*'
    }

    It 'accepts the signer when its root is in the pin list' {
        $hashes = @(InModuleScope SuiteCommon -Parameters @{ C = $script:Cert } { param($C) Get-SuiteCertificateChainHash -Certificate $C })
        InModuleScope SuiteCommon -Parameters @{ C = $script:Cert; Root = $hashes[-1] } {
            param($C, $Root)
            $saved = $script:SuiteUpdateIssuerPins
            $script:SuiteUpdateIssuerPins = @($Root)
            try { { Assert-SuiteSignerPinned -Certificate $C -Name 'x.exe' } | Should -Not -Throw }
            finally { $script:SuiteUpdateIssuerPins = $saved }
        }
    }

    It 'pins the two authorities that issue the signing certificate of the release' {
        $pins = InModuleScope SuiteCommon { @($script:SuiteUpdateIssuerPins) }
        $pins | Should -Contain '5367F20C7ADE0E2BCA790915056D086B720C33C1FA2A2661ACF787E3292E1270'
        $pins | Should -Contain '3D29798CC5D3F0644A7E0DC9CB1CADE523EA5EC83B335109B605BFEAA7D5F5C1'
    }
}

Describe 'Start-SuiteUpdateInstaller' {
    BeforeEach {
        $script:Exe = Join-Path $TestDrive ("Suite Setup's " + [guid]::NewGuid().ToString('N') + '.exe')
        Set-Content -LiteralPath $script:Exe -Value 'x' -Encoding ASCII
    }

    It 'writes a bootstrap that waits, checks the file again, runs the setup with a time limit, and relaunches' {
        $hash = Register-VerifiedInstaller -Path $script:Exe
        Mock -ModuleName SuiteCommon Start-Process { param($FilePath, $ArgumentList) $script:Started = @($ArgumentList); $script:StartedFile = $FilePath }
        $bootstrap = Start-SuiteUpdateInstaller -InstallerPath $script:Exe -WaitForProcessId 4242 -Relaunch 'C:\Tools\suite\start-suite.ps1'
        Test-Path -LiteralPath $bootstrap | Should -BeTrue
        $text = Get-Content -LiteralPath $bootstrap -Raw
        $text | Should -Match 'Wait-Process -Id 4242 -Timeout 120'
        $text | Should -Match 'Get-AuthenticodeSignature -LiteralPath \$installer'
        $text | Should -Match 'Get-FileHash -LiteralPath \$installer'
        $text | Should -Match ([regex]::Escape($hash))
        $text | Should -Match "Start-Process -FilePath \`$installer -ArgumentList '/S' -PassThru"
        $text | Should -Match 'WaitForExit\(600000\)'
        $text | Should -Match ([regex]::Escape('[System.IO.File]::Open($installer, ''Open'', ''Read'', ''Read'')'))
        $text | Should -Match ([regex]::Escape('$env:PSModulePath = '))
        $text | Should -Match "Suite Setup''s"
        $text | Should -Not -Match "-FilePath 'powershell\.exe'"
        $text | Should -Match 'if \(\$code -eq 0\) \{ Start-Process -FilePath ''[^'']*WindowsPowerShell\\v1\.0\\powershell\.exe'' .*start-suite\.ps1'
        $script:Started | Should -Contain ('"' + $bootstrap + '"')
        $script:Started | Should -Contain 'Hidden'
        $script:Started | Should -Contain '-NonInteractive'
        $script:StartedFile | Should -Be (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
        Remove-Item -LiteralPath $bootstrap -Force -ErrorAction SilentlyContinue
    }

    It 'puts the bootstrap beside the installer, in the folder of the download' {
        $null = Register-VerifiedInstaller -Path $script:Exe
        Mock -ModuleName SuiteCommon Start-Process { }
        $bootstrap = Start-SuiteUpdateInstaller -InstallerPath $script:Exe
        (Split-Path -Parent $bootstrap) | Should -Be (Split-Path -Parent $script:Exe)
        Remove-Item -LiteralPath $bootstrap -Force -ErrorAction SilentlyContinue
    }

    It 'refuses a missing installer' {
        { Start-SuiteUpdateInstaller -InstallerPath (Join-Path $TestDrive 'missing.exe') } | Should -Throw '*not found*'
    }

    It 'refuses a file that Get-SuiteUpdateDownload did not verify' {
        Mock -ModuleName SuiteCommon Start-Process { }
        { Start-SuiteUpdateInstaller -InstallerPath $script:Exe } | Should -Throw '*not verified*'
        Should -Invoke -ModuleName SuiteCommon Start-Process -Times 0 -Exactly
    }

    It 'refuses a file that changed after it was verified' {
        $null = Register-VerifiedInstaller -Path $script:Exe
        Set-Content -LiteralPath $script:Exe -Value 'swapped' -Encoding ASCII
        Mock -ModuleName SuiteCommon Start-Process { }
        { Start-SuiteUpdateInstaller -InstallerPath $script:Exe } | Should -Throw '*changed after*'
        Should -Invoke -ModuleName SuiteCommon Start-Process -Times 0 -Exactly
    }

    It 'writes a path with typographic quotes into the script so that it reads back as the same path' {
        $dir = Join-Path $TestDrive ('O' + [char]0x2019 + 'Brien ' + [char]0x2018 + 'x' + [char]0x201A + [char]0x201B + 'y')
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $exe = Join-Path $dir 'Setup.exe'
        Set-Content -LiteralPath $exe -Value 'x' -Encoding ASCII
        $null = Register-VerifiedInstaller -Path $exe
        Mock -ModuleName SuiteCommon Start-Process { }
        $bootstrap = Start-SuiteUpdateInstaller -InstallerPath $exe -Relaunch (Join-Path $dir 'start-suite.ps1')
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($bootstrap, [ref]$null, [ref]$errors)
        @($errors).Count | Should -Be 0
        $assign = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$installer' }, $true) | Select-Object -First 1
        $assign.Right.Expression.Value | Should -Be $exe
        Remove-Item -LiteralPath $bootstrap -Force -ErrorAction SilentlyContinue
    }

    It 'checks the signature in the bootstrap against the pinned signer name and a timestamp' {
        $null = Register-VerifiedInstaller -Path $script:Exe
        Mock -ModuleName SuiteCommon Start-Process { }
        $bootstrap = Start-SuiteUpdateInstaller -InstallerPath $script:Exe
        $text = Get-Content -LiteralPath $bootstrap -Raw
        $text | Should -Match 'TimeStamperCertificate'
        $text | Should -Match "Subject -eq 'CN=Jason Ulbright'"
        Remove-Item -LiteralPath $bootstrap -Force -ErrorAction SilentlyContinue
    }
}

Describe 'ConvertTo-SuiteNativeArgument' {
    BeforeAll {
        Add-Type -Namespace SuiteTest -Name Shell32 -MemberDefinition @'
[DllImport("shell32.dll", SetLastError = true)]
public static extern System.IntPtr CommandLineToArgvW([System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.LPWStr)] string commandLine, out int argc);
[DllImport("kernel32.dll")]
public static extern System.IntPtr LocalFree(System.IntPtr mem);
'@

        # Splits a command line the way a native program's startup code does.
        function Split-CommandLine {
            param([string]$CommandLine)
            $count = 0
            $ptr = [SuiteTest.Shell32]::CommandLineToArgvW($CommandLine, [ref]$count)
            try {
                $result = @()
                for ($i = 0; $i -lt $count; $i++) {
                    $result += [Runtime.InteropServices.Marshal]::PtrToStringUni([Runtime.InteropServices.Marshal]::ReadIntPtr($ptr, $i * [IntPtr]::Size))
                }
                return , $result
            }
            finally { [void][SuiteTest.Shell32]::LocalFree($ptr) }
        }
    }

    It 'survives the native command-line split for <Name>' -ForEach @(
        @{ Name = 'a plain path';              Value = 'C:\Tools\start-suite.ps1' }
        @{ Name = 'a path with spaces';        Value = 'C:\Program Files\App Packager Suite\start-suite.ps1' }
        @{ Name = 'a trailing backslash';      Value = 'C:\Users\Some One\Temp\' }
        @{ Name = 'a doubled trailing slash';  Value = 'C:\Some One\Temp\\' }
        @{ Name = 'a quote after backslashes'; Value = 'C:\a b\"c\\"d' }
        @{ Name = 'an apostrophe';             Value = "C:\Jason's Tools\x.ps1" }
        @{ Name = 'an empty string';           Value = '' }
    ) {
        $quoted = InModuleScope SuiteCommon -Parameters @{ V = $Value } { ConvertTo-SuiteNativeArgument -Value $V }
        $parsed = Split-CommandLine -CommandLine ('prog.exe -File ' + $quoted + ' tail')
        $parsed.Count | Should -Be 4
        $parsed[2] | Should -Be $Value
        $parsed[3] | Should -Be 'tail'
    }
}

Describe 'Start-SuiteUpdateInstaller with a real child process' {
    BeforeAll {
        # The signature part of the bootstrap is replaced by a pass, because the fake setup is not signed. The hash part runs for real.
        Mock -ModuleName SuiteCommon Get-SuiteUpdateSignatureLine { return @('$sigOk = $true') }
        $quote = [string][char]0x2019
        $script:InstallerDir = Join-Path $TestDrive ('fake installer ' + $quote + 'O' + [char]0x2018 + 'Brien')
        $script:RelaunchDir = Join-Path $TestDrive 'relaunch dir'
        New-Item -ItemType Directory -Path $script:RelaunchDir, $script:InstallerDir -Force | Out-Null

        $script:SetupMarker = Join-Path $script:InstallerDir 'setup-args.txt'
        $script:RelaunchMarker = Join-Path $script:RelaunchDir 'relaunch-argv.txt'
        $script:FakeSetup = Join-Path $script:InstallerDir 'SuiteSetup-fake.cmd'
        Set-Content -LiteralPath $script:FakeSetup -Value ('@echo off' + "`r`n" + 'echo %* > "%~dp0setup-args.txt"' + "`r`n" + 'exit /b 0') -Encoding ASCII
        $script:Relaunch = Join-Path $script:RelaunchDir 'start-suite.ps1'
        Set-Content -LiteralPath $script:Relaunch -Encoding ASCII -Value @(
            '$lines = [Environment]::GetCommandLineArgs()'
            ('Set-Content -LiteralPath ''' + $script:RelaunchMarker + ''' -Value $lines -Encoding ASCII')
        )

        # A process id that has already exited, so the bootstrap's wait ends at once.
        $done = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', 'exit 0' -PassThru -WindowStyle Hidden
        $done.WaitForExit()
        $script:GonePid = $done.Id

        $null = Register-VerifiedInstaller -Path $script:FakeSetup
        $script:Bootstrap = Start-SuiteUpdateInstaller -InstallerPath $script:FakeSetup -WaitForProcessId $script:GonePid -Relaunch $script:Relaunch

        $deadline = (Get-Date).AddSeconds(90)
        while (-not (Test-Path -LiteralPath $script:RelaunchMarker) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
    }

    AfterAll {
        if ($script:Bootstrap) { Remove-Item -LiteralPath $script:Bootstrap -Force -ErrorAction SilentlyContinue }
    }

    It 'writes the bootstrap into the folder of the installer, a folder with typographic quotes in its name' {
        $script:Bootstrap | Should -BeLike ($script:InstallerDir + '\*')
    }

    It 'runs the bootstrap that was started from a path with quotes' {
        Test-Path -LiteralPath $script:SetupMarker | Should -BeTrue
        (Get-Content -LiteralPath $script:SetupMarker -Raw).Trim() | Should -Be '/S'
    }

    It 'relaunches the script from a spaced folder as one argument' {
        Test-Path -LiteralPath $script:RelaunchMarker | Should -BeTrue
        $argv = @(Get-Content -LiteralPath $script:RelaunchMarker)
        $argv | Should -Contain $script:Relaunch
        $argv | Should -Contain '-File'
    }

    It 'deletes the installer and the bootstrap when it is done' {
        $deadline = (Get-Date).AddSeconds(30)
        while ((Test-Path -LiteralPath $script:Bootstrap) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
        Test-Path -LiteralPath $script:Bootstrap | Should -BeFalse
        Test-Path -LiteralPath $script:FakeSetup | Should -BeFalse
    }
}

Describe 'Start-SuiteUpdateInstaller with a file that changes after the check' {
    It 'does not run the file that replaced the verified one' {
        Mock -ModuleName SuiteCommon Get-SuiteUpdateSignatureLine { return @('$sigOk = $true') }
        $dir = Join-Path $TestDrive 'swap'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $marker = Join-Path $dir 'ran.txt'
        $setup = Join-Path $dir 'SuiteSetup-fake.cmd'
        Set-Content -LiteralPath $setup -Value ('@echo off' + "`r`n" + 'echo ran > "' + $marker + '"' + "`r`n" + 'exit /b 0') -Encoding ASCII
        $null = Register-VerifiedInstaller -Path $setup
        # The bootstrap waits for this process. The file is replaced while it waits.
        $sleeper = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', 'ping -n 6 127.0.0.1 >nul' -PassThru -WindowStyle Hidden
        $bootstrap = Start-SuiteUpdateInstaller -InstallerPath $setup -WaitForProcessId $sleeper.Id
        Set-Content -LiteralPath $setup -Value ('@echo off' + "`r`n" + 'echo evil > "' + $marker + '"') -Encoding ASCII
        $deadline = (Get-Date).AddSeconds(90)
        while ((Test-Path -LiteralPath $bootstrap) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
        Test-Path -LiteralPath $bootstrap | Should -BeFalse -Because 'the bootstrap deletes itself in every case'
        Test-Path -LiteralPath $marker | Should -BeFalse
        Test-Path -LiteralPath $setup | Should -BeFalse -Because 'a refused installer is deleted'
    }
}
