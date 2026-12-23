#Requires -Modules Pester

<#
.SYNOPSIS
    Pester 5.x tests for the audit fixes of the canonical SuiteCommon (Q-275): bounded downloads that Cancel can stop, state
    files that are written through a temp file under a lock, size limits on file reads, the CSV export and the STA relaunch.

.DESCRIPTION
    No network, no site and no window. The one download test uses a listener on the loopback address that never answers.
    The update installer tests are in SuiteCommon.Update.Tests.ps1.
#>

BeforeDiscovery {
    $script:CurlFile = Join-Path $env:SystemRoot 'System32\curl.exe'
    $script:HaveCurl = Test-Path -LiteralPath $script:CurlFile
}

BeforeAll {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
    Get-Module SuiteCommon | Remove-Module -Force -ErrorAction SilentlyContinue
    $script:Manifest = Join-Path (Split-Path $PSScriptRoot -Parent) 'SuiteCommon\SuiteCommon.psd1'
    Import-Module $script:Manifest -Force -DisableNameChecking
    $script:OrigLocalAppData = $env:LOCALAPPDATA
    $env:LOCALAPPDATA = Join-Path $TestDrive 'LocalAppData'
    New-Item -ItemType Directory -Path $env:LOCALAPPDATA -Force | Out-Null

    # Holds the file lock of a path in another runspace for a number of milliseconds. Returns when the lock is held.
    function Start-LockHolder {
        param([string]$Path, [int]$HoldMs)
        $signal = [hashtable]::Synchronized(@{ Held = $false })
        $rs = [runspacefactory]::CreateRunspace()
        $rs.Open()
        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        [void]$ps.AddScript({
                param($Manifest, $Target, $Hold, $Signal)
                Import-Module $Manifest -Force -DisableNameChecking
                $module = Get-Module SuiteCommon
                $lock = & $module { param($p) Enter-SuiteFileLock -Path $p -TimeoutMs 5000 } $Target
                $Signal.Held = [bool]$lock
                Start-Sleep -Milliseconds $Hold
                & $module { param($l) Exit-SuiteFileLock -Lock $l } $lock
            }).AddArgument($script:Manifest).AddArgument($Path).AddArgument($HoldMs).AddArgument($signal)
        $async = $ps.BeginInvoke()
        $until = (Get-Date).AddSeconds(20)
        while (-not $signal.Held -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 20 }
        if (-not $signal.Held) { throw 'The lock holder did not get the lock.' }
        return [pscustomobject]@{ PowerShell = $ps; Async = $async; Runspace = $rs }
    }

    function Stop-LockHolder {
        param($Holder)
        try { [void]$Holder.PowerShell.EndInvoke($Holder.Async) } catch { $null = $_ }
        $Holder.PowerShell.Dispose()
        $Holder.Runspace.Dispose()
    }

    Add-Type -Namespace SuiteAuditTest -Name Shell32 -MemberDefinition @'
[DllImport("shell32.dll", SetLastError = true)]
public static extern System.IntPtr CommandLineToArgvW([System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.LPWStr)] string commandLine, out int argc);
[DllImport("kernel32.dll")]
public static extern System.IntPtr LocalFree(System.IntPtr mem);
'@

    function Split-CommandLine {
        param([string]$CommandLine)
        $count = 0
        $ptr = [SuiteAuditTest.Shell32]::CommandLineToArgvW($CommandLine, [ref]$count)
        try {
            $result = @()
            for ($i = 0; $i -lt $count; $i++) {
                $result += [Runtime.InteropServices.Marshal]::PtrToStringUni([Runtime.InteropServices.Marshal]::ReadIntPtr($ptr, $i * [IntPtr]::Size))
            }
            return , $result
        }
        finally { [void][SuiteAuditTest.Shell32]::LocalFree($ptr) }
    }
}

AfterAll {
    $env:LOCALAPPDATA = $script:OrigLocalAppData
    Get-Module SuiteCommon | Remove-Module -Force -ErrorAction SilentlyContinue
}

Describe 'The exports' {
    It 'exports the native argument quoting, the CSV helpers and the STA relaunch argument' {
        foreach ($name in 'ConvertTo-SuiteNativeArgument', 'ConvertTo-SuiteCsvSafeValue', 'Export-SuiteCsv', 'Get-SuiteStaRelaunchArgument') {
            Get-Command -Module SuiteCommon -Name $name -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty -Because $name
        }
    }
}

Describe 'Invoke-SuiteHttpGet' {
    It 'refuses a URL that is not https' {
        { Invoke-SuiteHttpGet -Url 'http://example.invalid/x' } | Should -Throw '*https*'
    }

    It 'sends the https-only rule for redirects and a size limit to curl' {
        $script:CurlArgs = $null
        Mock -ModuleName SuiteCommon Get-SuiteCurlPath { 'C:\Windows\System32\curl.exe' }
        Mock -ModuleName SuiteCommon Invoke-SuiteCurl {
            $script:CurlArgs = @($ArgumentList)
            [pscustomobject]@{ ExitCode = 0; StdOut = 'body'; StdErr = '' }
        }
        (Invoke-SuiteHttpGet -Url 'https://example.invalid/x') | Should -Be 'body'
        $script:CurlArgs | Should -Contain '--proto'
        $script:CurlArgs | Should -Contain '--proto-redir'
        $script:CurlArgs | Should -Contain '--max-filesize'
        $script:CurlArgs[([array]::IndexOf($script:CurlArgs, '--proto') + 1)] | Should -Be '=https'
        $script:CurlArgs[([array]::IndexOf($script:CurlArgs, '--proto-redir') + 1)] | Should -Be '=https'
        [long]$script:CurlArgs[([array]::IndexOf($script:CurlArgs, '--max-filesize') + 1)] | Should -BeLessOrEqual 5000000
    }

    It 'allows a larger body only for a file download' {
        $script:CurlArgs = $null
        Mock -ModuleName SuiteCommon Get-SuiteCurlPath { 'C:\Windows\System32\curl.exe' }
        Mock -ModuleName SuiteCommon Invoke-SuiteCurl {
            $script:CurlArgs = @($ArgumentList)
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        $null = Invoke-SuiteHttpGet -Url 'https://example.invalid/x.exe' -OutFile (Join-Path $TestDrive 'x.exe')
        [long]$script:CurlArgs[([array]::IndexOf($script:CurlArgs, '--max-filesize') + 1)] | Should -BeGreaterThan 5000000
    }

    It 'starts curl from the system folder and not by its bare name' {
        $path = InModuleScope SuiteCommon { Get-SuiteCurlPath }
        if ($path) { $path | Should -Be (Join-Path $env:SystemRoot 'System32\curl.exe') }
    }

    It 'does not narrow the protocols that the process already allows' {
        $before = [Net.ServicePointManager]::SecurityProtocol
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls11 -bor [Net.SecurityProtocolType]::Tls12
            Mock -ModuleName SuiteCommon Get-SuiteCurlPath { 'C:\Windows\System32\curl.exe' }
            Mock -ModuleName SuiteCommon Invoke-SuiteCurl { [pscustomobject]@{ ExitCode = 0; StdOut = 'x'; StdErr = '' } }
            $null = Invoke-SuiteHttpGet -Url 'https://example.invalid/x'
            ([Net.ServicePointManager]::SecurityProtocol -band [Net.SecurityProtocolType]::Tls11) | Should -Not -Be 0
            ([Net.ServicePointManager]::SecurityProtocol -band [Net.SecurityProtocolType]::Tls12) | Should -Not -Be 0
        }
        finally { [Net.ServicePointManager]::SecurityProtocol = $before }
    }

    It 'stops curl and throws when the cancel flag is set' -Skip:(-not $script:HaveCurl) {
        $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $state = [hashtable]::Synchronized(@{ Cancel = $false })
        $rs = [runspacefactory]::CreateRunspace()
        $rs.Open()
        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        try {
            $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
            [void]$ps.AddScript({
                    param($Manifest, $Url, $State)
                    Import-Module $Manifest -Force -DisableNameChecking
                    try { [void](Invoke-SuiteHttpGet -Url $Url -TimeoutSeconds 120 -CancelState $State); 'done' }
                    catch { $_.Exception.GetType().Name }
                }).AddArgument($script:Manifest).AddArgument(('https://127.0.0.1:{0}/x' -f $port)).AddArgument($state)
            $async = $ps.BeginInvoke()
            Start-Sleep -Milliseconds 2500
            $async.IsCompleted | Should -BeFalse -Because 'the listener never answers, so curl waits'
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            $state['Cancel'] = $true
            $finished = $async.AsyncWaitHandle.WaitOne(20000)
            $finished | Should -BeTrue
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 15
            @($ps.EndInvoke($async))[0] | Should -Be 'OperationCanceledException'
        }
        finally {
            $state['Cancel'] = $true
            $ps.Dispose(); $rs.Dispose(); $listener.Stop()
        }
    }
}

Describe 'File reads have a size limit' {
    BeforeAll {
        $script:Big = Join-Path $TestDrive 'big.json'
        $stream = [System.IO.File]::Create($script:Big)
        try {
            $head = [System.Text.Encoding]::ASCII.GetBytes('{ "A": "x')
            $stream.Write($head, 0, $head.Length)
            $stream.SetLength(6MB)
            $stream.Position = 6MB
            $tail = [System.Text.Encoding]::ASCII.GetBytes('" }')
            $stream.Write($tail, 0, $tail.Length)
        }
        finally { $stream.Dispose() }
    }

    It 'Read-SuiteSettings returns the defaults for a file over the limit' {
        $s = Read-SuiteSettings -Path $script:Big -Defaults @{ A = 'default' }
        $s['A'] | Should -Be 'default'
    }

    It 'Read-SuiteUpdateCache returns nothing for a file over the limit' {
        $dir = Split-Path -Parent (Get-SuiteUpdateCachePath)
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Copy-Item -LiteralPath $script:Big -Destination (Get-SuiteUpdateCachePath) -Force
        Read-SuiteUpdateCache | Should -BeNullOrEmpty
    }

    It 'Get-SuiteActiveSite ignores an active-site.json over the limit' {
        $root = Join-Path $TestDrive 'datagate'
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        Copy-Item -LiteralPath $script:Big -Destination (Join-Path $root 'active-site.json') -Force
        Get-SuiteActiveSite -DataRoot $root -IgnoreEnvironment | Should -BeNullOrEmpty
    }

    It 'still reads a normal file' {
        $p = Join-Path $TestDrive 'small.json'
        Set-Content -LiteralPath $p -Value '{ "A": "from file" }' -Encoding ASCII
        (Read-SuiteSettings -Path $p -Defaults @{ A = 'default' })['A'] | Should -Be 'from file'
    }
}

Describe 'State files are written through a temp file under the lock of the file' {
    It 'Save-WindowState waits for the lock and leaves a whole file' {
        $path = Join-Path $TestDrive 'ws\window.json'
        New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
        $w = [pscustomobject]@{ Left = 10.0; Top = 20.0; Width = 800.0; Height = 600.0; WindowState = [System.Windows.WindowState]::Normal; RestoreBounds = $null }
        $holder = Start-LockHolder -Path $path -HoldMs 1500
        try {
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            Save-WindowState -Window $w -Path $path
            $clock.ElapsedMilliseconds | Should -BeGreaterThan 900
        }
        finally { Stop-LockHolder -Holder $holder }
        (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).Width | Should -Be 800
        @(Get-ChildItem -LiteralPath (Split-Path $path -Parent) -Filter '*.tmp').Count | Should -Be 0
    }

    It 'Save-SuiteUpdateCache waits for the lock and leaves a whole file' {
        $path = Get-SuiteUpdateCachePath
        New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
        $holder = Start-LockHolder -Path $path -HoldMs 1500
        try {
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            Save-SuiteUpdateCache -LatestVersion '2026.12.23.0150' -ReleaseUrl 'https://github.com/jasonulbright/app-packager-suite/releases/tag/v2026.12.23.0150'
            $clock.ElapsedMilliseconds | Should -BeGreaterThan 900
        }
        finally { Stop-LockHolder -Holder $holder }
        (Read-SuiteUpdateCache).LatestVersion | Should -Be '2026.12.23.0150'
        @(Get-ChildItem -LiteralPath (Split-Path $path -Parent) -Filter '*.tmp').Count | Should -Be 0
    }

    It 'Save-SuiteSettings waits for the lock of the file' {
        $path = Join-Path $TestDrive 'settings-lock.json'
        $holder = Start-LockHolder -Path $path -HoldMs 1500
        try {
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            Save-SuiteSettings -Path $path -Settings @{ A = 1 } | Should -BeTrue
            $clock.ElapsedMilliseconds | Should -BeGreaterThan 900
        }
        finally { Stop-LockHolder -Holder $holder }
        (Get-Content -LiteralPath $path -Raw) | Should -Match '"A"'
    }

    It 'Save-SuiteSettings still writes when the lock stays held, so that a hung process does not stop a save' {
        $path = Join-Path $TestDrive 'settings-held.json'
        $holder = Start-LockHolder -Path $path -HoldMs 9000
        try {
            Save-SuiteSettings -Path $path -Settings @{ A = 2 } | Should -BeTrue
        }
        finally { Stop-LockHolder -Holder $holder }
        (Get-Content -LiteralPath $path -Raw) | Should -Match '2'
    }

    It 'Save-SuiteToolPrefs reads and changes the site file under its lock' {
        $toolFolder = Join-Path $TestDrive 'sitetool'
        New-Item -ItemType Directory -Path $toolFolder -Force | Out-Null
        $sitePrefs = Join-Path $toolFolder 'prefs.json'
        Set-Content -LiteralPath $sitePrefs -Value '{ "SQLServer": "old" }' -Encoding ASCII
        $site = [pscustomobject]@{ Active = $true; ToolFolder = $toolFolder; SiteCode = 'AB1'; SiteFolder = 'AB1'; SiteRoot = (Join-Path $TestDrive 'siteroot'); DataRoot = $TestDrive }
        $holder = Start-LockHolder -Path $sitePrefs -HoldMs 1500
        try {
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            [void](Save-SuiteToolPrefs -Path (Join-Path $TestDrive 'legacy.json') -Settings @{ SQLServer = 'new'; DarkMode = $true } -Site $site -SiteKeys @('SiteCode', 'SQLServer'))
            $clock.ElapsedMilliseconds | Should -BeGreaterThan 900
        }
        finally { Stop-LockHolder -Holder $holder }
        (Get-Content -LiteralPath $sitePrefs -Raw | ConvertFrom-Json).SQLServer | Should -Be 'new'
    }
}

Describe 'ConvertTo-SuiteCsvSafeValue' {
    It 'puts a quote in front of <Name>' -ForEach @(
        @{ Name = 'a formula';               Value = '=HYPERLINK("http://x","Open")'; Expected = '''=HYPERLINK("http://x","Open")' }
        @{ Name = 'an at sign';              Value = '@SUM(A1)';                      Expected = '''@SUM(A1)' }
        @{ Name = 'a plus formula';          Value = '+cmd|calc';                     Expected = '''+cmd|calc' }
        @{ Name = 'a minus formula';         Value = '-2+3+cmd';                      Expected = '''-2+3+cmd' }
        @{ Name = 'a tab';                   Value = "`tx";                           Expected = "'`tx" }
        @{ Name = 'a carriage return';       Value = "`rx";                           Expected = "'`rx" }
        @{ Name = 'a space before a formula'; Value = ' =1+1';                        Expected = "' =1+1" }
    ) {
        ConvertTo-SuiteCsvSafeValue -Value $Value | Should -Be $Expected
    }

    It 'leaves <Name> as it is' -ForEach @(
        @{ Name = 'a plain name';     Value = 'Collection A' }
        @{ Name = 'a negative number'; Value = '-5' }
        @{ Name = 'a decimal number'; Value = '+1.5' }
        @{ Name = 'an empty string';  Value = '' }
        @{ Name = 'an e-mail address'; Value = 'a=b@example.com' }
    ) {
        ConvertTo-SuiteCsvSafeValue -Value $Value | Should -Be $Value
    }

    It 'returns an empty string for null' {
        ConvertTo-SuiteCsvSafeValue -Value $null | Should -Be ''
    }
}

Describe 'Export-SuiteCsv' {
    It 'writes every text cell that starts like a formula with a quote in front, as UTF-8 with a byte order mark' {
        $path = Join-Path $TestDrive 'out\export.csv'
        $rows = @(
            [pscustomobject]@{ Name = '=HYPERLINK("http://x","Open")'; Comment = '@x'; Count = 5; Delta = '-7' }
            [pscustomobject]@{ Name = 'Normal'; Comment = ('caf' + [char]0x00E9); Count = 6; Delta = '-cmd' }
        )
        Export-SuiteCsv -InputObject $rows -Path $path
        $bytes = [System.IO.File]::ReadAllBytes($path)
        $bytes[0] | Should -Be 0xEF
        $bytes[1] | Should -Be 0xBB
        $bytes[2] | Should -Be 0xBF
        $back = @(Import-Csv -LiteralPath $path)
        $back[0].Name | Should -Be '''=HYPERLINK("http://x","Open")'
        $back[0].Comment | Should -Be '''@x'
        $back[0].Count | Should -Be '5'
        $back[0].Delta | Should -Be '-7'
        $back[1].Comment | Should -Be ('caf' + [char]0x00E9)
        $back[1].Delta | Should -Be '''-cmd'
        @(Get-ChildItem -LiteralPath (Split-Path $path -Parent) -Filter '*.tmp').Count | Should -Be 0
    }

    It 'replaces an existing file whole' {
        $path = Join-Path $TestDrive 'replace.csv'
        Set-Content -LiteralPath $path -Value 'old' -Encoding ASCII
        Export-SuiteCsv -InputObject @([pscustomobject]@{ A = 'new' }) -Path $path
        (Get-Content -LiteralPath $path -Raw) | Should -Not -Match 'old'
        (Import-Csv -LiteralPath $path)[0].A | Should -Be 'new'
    }
}

Describe 'Get-SuiteStaRelaunchArgument' {
    It 'gives the script path and each value as one argument for <Name>' -ForEach @(
        @{ Name = 'a plain path';      Path = 'C:\Tools\start-tool.ps1';                       Value = 'MCM' }
        @{ Name = 'a path with space'; Path = 'C:\Program Files\App Packager Suite\a\start-tool.ps1'; Value = 'cm01.contoso.com' }
        @{ Name = 'an apostrophe';     Path = "C:\Jason's Tools\start-tool.ps1";               Value = "O'Brien" }
        @{ Name = 'a value with quote'; Path = 'C:\a b\start-tool.ps1';                        Value = 'say "hi" there' }
        @{ Name = 'a value with a trailing backslash'; Path = 'C:\a b\start-tool.ps1';         Value = 'C:\Some Folder\' }
    ) {
        $text = Get-SuiteStaRelaunchArgument -ScriptPath $Path -BoundParameter ([ordered]@{ SiteCode = $Value })
        $argv = Split-CommandLine -CommandLine ('powershell.exe ' + $text)
        $argv | Should -Contain '-STA'
        $argv[([array]::IndexOf($argv, '-File') + 1)] | Should -Be $Path
        $argv[([array]::IndexOf($argv, '-SiteCode') + 1)] | Should -Be $Value
    }

    It 'passes a switch without a value and joins a list into one argument' {
        $text = Get-SuiteStaRelaunchArgument -ScriptPath 'C:\a b\start-tool.ps1' -BoundParameter ([ordered]@{ Quiet = [switch]$true; Skipped = [switch]$false; ComputerName = @('A', 'B C') })
        $argv = Split-CommandLine -CommandLine ('powershell.exe ' + $text)
        $argv | Should -Contain '-Quiet'
        $argv | Should -Not -Contain '-Skipped'
        $argv[([array]::IndexOf($argv, '-ComputerName') + 1)] | Should -Be 'A,B C'
    }

    It 'refuses a parameter name that is not a name' {
        { Get-SuiteStaRelaunchArgument -ScriptPath 'C:\a\x.ps1' -BoundParameter @{ 'X; calc' = 'y' } } | Should -Throw
    }

    It 'quotes a path as the launcher does for a path that Windows allows' {
        foreach ($p in 'C:\Tools\start-suite.ps1', 'C:\Program Files\AppPackager Suite\start-suite.ps1', "C:\Jason's Tools\start-suite.ps1", 'D:\a & b\start-suite.ps1') {
            ('"{0}"' -f $p) | Should -Be (ConvertTo-SuiteNativeArgument -Value $p)
        }
    }
}
