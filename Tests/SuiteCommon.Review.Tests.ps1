#requires -Module Pester
<#
.SYNOPSIS
    Headless tests of the review findings of the work off the UI thread: the handoff guards, the error that a worker
    writes without throwing, the Cancel while the site connection is made, and the disposal of an abandoned pipeline.

.DESCRIPTION
    The tests of the handoff files are in SuiteCommon.Handoff.Tests.ps1 and the ones of the work dialog in
    SuiteCommon.UiWork.Tests.ps1. This file adds the checks that run the worker script of Invoke-SuiteUiWork in a
    runspace with stubs of the site commands. No window opens. Nothing touches the real profile or a site.
#>

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    Get-Module SuiteCommon | Remove-Module -Force -ErrorAction SilentlyContinue
    $script:manifest = Join-Path $script:RepoRoot 'SuiteCommon\SuiteCommon.psd1'
    Import-Module $script:manifest -Force -DisableNameChecking -WarningAction SilentlyContinue -ErrorAction Stop

    function New-PlanJson {
        param([string]$Producer = 'UpdatePlanner')
        return ('{{ "Format": "SuiteRingPlan", "SchemaVersion": 1, "CreatedUtc": "2026-11-23T10:00:00Z", "Producer": {{ "Name": "{0}", "Version": "1.2.3" }}, "Site": {{ "SiteCode": "AB1" }}, "Rings": [ ] }}' -f $Producer)
    }

    function Wait-Handle {
        param($Handle, [int]$TimeoutSec = 30)
        $until = (Get-Date).AddSeconds($TimeoutSec)
        while (-not (Receive-SuiteBgWork -Handle $Handle)) {
            if ((Get-Date) -gt $until) { throw 'The background work did not end.' }
            Start-Sleep -Milliseconds 50
        }
    }

    # Stops a handle of Start-SuiteBgWork and reaps its pipeline, for the teardown of a test (also after a failure).
    function Remove-TestBgHandle {
        param($Handle, [int]$TimeoutSec = 30)
        if (-not $Handle) { return }
        $yard = @(Stop-SuiteBgWork -Handle $Handle -Discard)
        $until = (Get-Date).AddSeconds($TimeoutSec)
        while ($yard.Count -gt 0 -and (Get-Date) -lt $until) {
            Start-Sleep -Milliseconds 50
            $yard = @(Stop-SuiteBgWork -Graveyard $yard)
        }
    }

    # True when the pipeline is disposed: a disposed PowerShell object refuses a change with an ObjectDisposedException.
    function Test-PipelineDisposed {
        param($PowerShell)
        try { [void]$PowerShell.AddScript('1') }
        catch {
            $e = $_.Exception
            while ($e) {
                if ($e -is [System.ObjectDisposedException]) { return $true }
                $e = $e.InnerException
            }
        }
        return $false
    }

    # A runspace with stubs of the site commands. Connect-CMSite counts its calls in the variable that is named by
    # RV_CONNECT_CALLS, and Disconnect-CMSite counts in RV_DISCONNECT_CALLS. The stub of the connection waits on a
    # release signal of the test, at most RV_CONNECT_MS, so that a test can act while the worker is connecting.
    # Without -Hold the signal is set at once. Open-StubConnection sets it, and every test sets it in its finally block.
    function New-StubRunspace {
        param([int]$ConnectMs = 30000, [bool]$Connected = $true, [string]$InfoProvider = 'prov', [switch]$Hold)
        $rs = New-SuiteBgRunspace -ModulePath $script:manifest
        $env:RV_CONNECT_CALLS = '0'
        $env:RV_DISCONNECT_CALLS = '0'
        $env:RV_CONNECT_PROVIDER = $null
        # The stubs read their settings from the environment of the process, which the runspace shares.
        $env:RV_CONNECT_MS = [string]$ConnectMs
        $env:RV_CONNECTED = [string]$Connected
        $env:RV_INFO_PROVIDER = $InfoProvider
        $env:RV_DRIVE_PROVIDER = $null
        $script:RvRelease = New-Object System.Threading.ManualResetEventSlim (-not $Hold)
        $rs.SessionStateProxy.SetVariable('RvRelease', $script:RvRelease)
        $stubs = [powershell]::Create()
        $stubs.Runspace = $rs
        [void]$stubs.AddScript({
                function global:Get-CMConnectionInfo { [pscustomobject]@{ SiteCode = 'ABC'; SMSProvider = $env:RV_INFO_PROVIDER } }
                # The drive of the site in these tests is a folder; RV_DRIVE_PROVIDER names the server that it serves.
                function global:Test-SuiteCMDriveProvider { param($Drive, $Provider) -not $env:RV_DRIVE_PROVIDER -or $Provider -eq $env:RV_DRIVE_PROVIDER }
                function global:Test-CMConnection { $env:RV_CONNECTED -eq 'True' }
                function global:Disconnect-CMSite { $env:RV_DISCONNECT_CALLS = [string]([int]$env:RV_DISCONNECT_CALLS + 1); $env:RV_CONNECTED = 'False' }
                # The worker names the connection command with its module, so the stub replaces the one of the module.
                & (Get-Module SuiteCommon) {
                    function script:Connect-CMSite {
                        param($SiteCode, $SMSProvider)
                        $env:RV_CONNECT_CALLS = [string]([int]$env:RV_CONNECT_CALLS + 1)
                        $env:RV_CONNECT_PROVIDER = [string]$SMSProvider
                        # Short waits, so that a stop of the pipeline ends the stub between two of them.
                        $deadline = (Get-Date).AddMilliseconds([int]$env:RV_CONNECT_MS)
                        do { $released = $global:RvRelease.Wait(25) } until ($released -or (Get-Date) -ge $deadline)
                        $true
                    }
                }
            })
        [void]$stubs.Invoke()
        $stubs.Dispose()
        return $rs
    }

    # Lets the stub of Connect-CMSite return.
    function Open-StubConnection {
        if ($script:RvRelease) { $script:RvRelease.Set() }
    }
}

AfterAll {
    Get-Module SuiteCommon | Remove-Module -Force -ErrorAction SilentlyContinue
    $script:RvRelease = $null
    $env:RV_CONNECT_CALLS = $null
    $env:RV_DISCONNECT_CALLS = $null
    $env:RV_CONNECT_PROVIDER = $null
    $env:RV_CONNECT_MS = $null
    $env:RV_CONNECTED = $null
    $env:RV_INFO_PROVIDER = $null
}

Describe 'Write-SuiteHandoff review guards' {
    It 'refuses a text that is nested too deep to check, and writes nothing' {
        $deep = '{"a":' * 14 + '{"password":"x"}' + '}' * 14
        $root = Join-Path $TestDrive 'deep'
        $r = Write-SuiteHandoff -SiteCode 'AB1' -Kind 'ring-plan' -Json $deep -DataRoot $root
        $r.Ok | Should -BeFalse
        $r.Message | Should -Match 'cannot be checked'
        Test-Path -LiteralPath $r.Path | Should -BeFalse
    }

    It 'still refuses a secret name and accepts a shallow clean object' {
        $root = Join-Path $TestDrive 'shallow'
        (Write-SuiteHandoff -SiteCode 'AB1' -Kind 'ring-plan' -Json '{"a":{"b":{"token":"x"}}}' -DataRoot $root).Ok | Should -BeFalse
        (Write-SuiteHandoff -SiteCode 'AB1' -Kind 'ring-plan' -Json (New-PlanJson) -DataRoot $root).Ok | Should -BeTrue
    }

    It 'refuses a one-element array and a longer array' {
        $root = Join-Path $TestDrive 'array'
        $one = Write-SuiteHandoff -SiteCode 'AB1' -Kind 'ring-plan' -Json ('[ ' + (New-PlanJson) + ' ]') -DataRoot $root
        $one.Ok | Should -BeFalse
        $one.Message | Should -Match 'not a JSON object'
        (Write-SuiteHandoff -SiteCode 'AB1' -Kind 'ring-plan' -Json ('[ ' + (New-PlanJson) + ', ' + (New-PlanJson) + ' ]') -DataRoot $root).Ok | Should -BeFalse
        Test-Path -LiteralPath $one.Path | Should -BeFalse
    }

    It 'writes below the location of the runspace when the data root is relative' {
        $base = Join-Path $TestDrive 'relwrite'
        $loc = Join-Path $base 'loc'
        $proc = Join-Path $base 'proc'
        [void](New-Item -ItemType Directory -Path $loc, $proc -Force)
        $saved = [Environment]::CurrentDirectory
        try {
            [Environment]::CurrentDirectory = $proc
            Push-Location -LiteralPath $loc
            $r = Write-SuiteHandoff -SiteCode 'AB1' -Kind 'ring-plan' -Json (New-PlanJson) -DataRoot 'data'
        }
        finally { Pop-Location; [Environment]::CurrentDirectory = $saved }
        $r.Ok | Should -BeTrue -Because $r.Message
        Test-Path -LiteralPath (Join-Path $loc 'data\sites\AB1\handoff\ring-plan.json') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $proc 'data') | Should -BeFalse
    }
}

Describe 'Read-SuiteHandoff review guards' {
    It 'calls a file with a one-element array malformed' {
        $file = Join-Path $TestDrive 'array.json'
        [IO.File]::WriteAllText($file, ('[ ' + (New-PlanJson) + ' ]'))
        $r = Read-SuiteHandoff -Path $file -ExpectedKind 'SuiteRingPlan' -NowUtc ([datetime]'2026-11-23 12:00:00')
        $r.Status | Should -Be 'Malformed'
        $r.Data | Should -BeNullOrEmpty
    }

    It 'reads the file that it finds, not the file of the process directory, for a relative path' {
        $base = Join-Path $TestDrive 'relread'
        $loc = Join-Path $base 'loc'
        $proc = Join-Path $base 'proc'
        [void](New-Item -ItemType Directory -Path $loc, $proc -Force)
        [IO.File]::WriteAllText((Join-Path $loc 'plan.json'), (New-PlanJson -Producer 'FromLocation'))
        [IO.File]::WriteAllText((Join-Path $proc 'plan.json'), (New-PlanJson -Producer 'FromProcess'))
        $saved = [Environment]::CurrentDirectory
        try {
            [Environment]::CurrentDirectory = $proc
            Push-Location -LiteralPath $loc
            $r = Read-SuiteHandoff -Path 'plan.json' -ExpectedKind 'SuiteRingPlan' -NowUtc ([datetime]'2026-11-23 12:00:00')
        }
        finally { Pop-Location; [Environment]::CurrentDirectory = $saved }
        $r.Status | Should -Be 'Ok'
        $r.ProducerName | Should -Be 'FromLocation'
    }
}

Describe 'An error that the work writes without throwing' {
    BeforeAll {
        $script:rsErr = New-SuiteBgRunspace -ModulePath $script:manifest
        $script:worker = & (Get-Module SuiteCommon) { Get-SuiteUiWorkScript }
    }
    AfterAll { $script:rsErr.Close(); $script:rsErr.Dispose() }

    It 'is kept in State.StreamError with the result of the first step, and State.Error stays empty' {
        $work = { param($State) $State['Result'] = 'step 1 done'; Write-Error 'step 2 failed' }
        $h = Start-SuiteBgWork -Runspace $script:rsErr -ScriptBlock $script:worker -ArgumentList '', '', $work.ToString(), @() -NoTimer
        Wait-Handle $h
        $h.State['StreamError'].Exception.Message | Should -Be 'step 2 failed'
        $h.State['StreamErrorCount'] | Should -Be 1
        $h.State['Error'] | Should -BeNullOrEmpty
        $h.State['Result'] | Should -Be 'step 1 done'
    }

    It 'leaves the stream error empty for a clean run' {
        $work = { param($State) $State['Result'] = 'done' }
        $h = Start-SuiteBgWork -Runspace $script:rsErr -ScriptBlock $script:worker -ArgumentList '', '', $work.ToString(), @() -NoTimer
        Wait-Handle $h
        $h.State['StreamError'] | Should -BeNullOrEmpty
        $h.State['StreamErrorCount'] | Should -Be 0
        $h.State['ErrorRecord'] | Should -BeNullOrEmpty
        $h.State['Result'] | Should -Be 'done'
    }

    It 'does not change the error preference of the worker' {
        $work = { param($State) $State['Pref'] = [string]$ErrorActionPreference }
        $h = Start-SuiteBgWork -Runspace $script:rsErr -ScriptBlock $script:worker -ArgumentList '', '', $work.ToString(), @() -NoTimer
        Wait-Handle $h
        $h.State['Pref'] | Should -Be 'Continue'
    }

    It 'does not stop the work under -ErrorAction Continue: the next steps run and each error is counted' {
        # A child of a new test directory that the test does not create: the same on every machine and drive layout.
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $dir -Force)
        $missing = Join-Path $dir 'not-created'
        Test-Path -LiteralPath $missing | Should -BeFalse
        $work = {
            param($State, $Missing)
            Write-Error 'first error' -ErrorAction Continue
            $State['Result'] = 'step 2 ran'
            $null = Get-Item -LiteralPath $Missing -ErrorAction Continue
            $State['Last'] = 'step 3 ran'
        }
        $h = Start-SuiteBgWork -Runspace $script:rsErr -ScriptBlock $script:worker -ArgumentList '', '', $work.ToString(), @($missing) -NoTimer
        Wait-Handle $h
        $h.State['Result'] | Should -Be 'step 2 ran'
        $h.State['Last'] | Should -Be 'step 3 ran'
        $h.State['StreamErrorCount'] | Should -Be 2
        $h.State['StreamError'].Exception.Message | Should -Be 'first error'
        $h.State['Error'] | Should -BeNullOrEmpty
    }

    It 'does not hide a work that throws: Error is the thrown message and the stream error is kept as well' {
        $work = { param($State) Write-Error 'quiet one' -ErrorAction Continue; throw 'the site said no' }
        $h = Start-SuiteBgWork -Runspace $script:rsErr -ScriptBlock $script:worker -ArgumentList '', '', $work.ToString(), @() -NoTimer
        Wait-Handle $h
        $h.State['Error'] | Should -Be 'the site said no'
        $h.State['StreamError'].Exception.Message | Should -Be 'quiet one'
    }

    It 'seeds the first progress text before the worker starts' {
        $work = { param($State) $State['Seen'] = [string]$State['Progress'] }
        $h = Start-SuiteBgWork -Runspace $script:rsErr -ScriptBlock $work -InitialProgress 'first text' -NoTimer
        Wait-Handle $h
        $h.State['Seen'] | Should -Be 'first text'
        $h.State['Progress'] | Should -Be 'first text'
    }

    It 'stops delivering queued items when read-only work is cancelled inside the tick' {
        $work = { param($State) 1..5 | ForEach-Object { $State['Queue'].Enqueue($_) } }
        $script:delivered = 0
        $script:cancelHandle = $null
        $onItem = { param($Item, $State) $script:delivered++; $script:cancelHandle.Discarded = $true }
        $h = $null
        try {
            $h = Start-SuiteBgWork -Runspace $script:rsErr -ScriptBlock $work -OnItem $onItem -MaxItemsPerTick 200 -NoTimer
            $script:cancelHandle = $h
            $until = (Get-Date).AddSeconds(30)
            while (-not $h.State['Done'] -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 50 }
            Receive-SuiteBgWork -Handle $h | Should -BeTrue
            $script:delivered | Should -Be 1
        }
        finally { Remove-TestBgHandle -Handle $h }
    }

    It 'does not call OnDone for work that was discarded in the tick that would end it' {
        $script:doneCalls = 0
        $script:cancelHandle2 = $null
        $work = { param($State) $State['Queue'].Enqueue(1) }
        $onItem = { param($Item, $State) $script:cancelHandle2.Discarded = $true }
        $onDone = { param($State) $script:doneCalls++ }
        $h = $null
        try {
            $h = Start-SuiteBgWork -Runspace $script:rsErr -ScriptBlock $work -OnItem $onItem -OnDone $onDone -MaxItemsPerTick 10 -NoTimer
            $script:cancelHandle2 = $h
            $until = (Get-Date).AddSeconds(30)
            while (-not $h.State['Done'] -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 50 }
            Receive-SuiteBgWork -Handle $h | Should -BeTrue
            $script:doneCalls | Should -Be 0
            $h.Finished | Should -BeFalse
        }
        finally { Remove-TestBgHandle -Handle $h }
    }
}

Describe 'The site connection of the worker script' {
    BeforeAll {
        $script:worker = & (Get-Module SuiteCommon) { Get-SuiteUiWorkScript }
        $script:work = { param($State) $State['Result'] = 'ran' }
    }

    It 'enters the site drive again when the location is not on it, and marks the connection phase' {
        $rs = New-StubRunspace -Hold
        try {
            $h = Start-SuiteBgWork -Runspace $rs -ScriptBlock $script:worker -ArgumentList 'ABC', 'prov', $script:work.ToString(), @() -NoTimer
            $sawConnecting = $false
            $until = (Get-Date).AddSeconds(30)
            while (-not (Receive-SuiteBgWork -Handle $h)) {
                # The connection is held until the test has seen the phase.
                if ($h.State['Connecting']) { $sawConnecting = $true; Open-StubConnection }
                if ((Get-Date) -gt $until) { throw 'The background work did not end.' }
                Start-Sleep -Milliseconds 25
            }
            $sawConnecting | Should -BeTrue
            $h.State['Connecting'] | Should -BeFalse
            $h.State['Result'] | Should -Be 'ran'
            [int]$env:RV_CONNECT_CALLS | Should -Be 1
        }
        finally { Open-StubConnection; $rs.Close(); $rs.Dispose() }
    }

    It 'calls the connection command of the library when a tool module exports one of the same name' {
        $rs = New-StubRunspace -InfoProvider 'other'
        $handle = $null
        try {
            $shadow = [powershell]::Create()
            $shadow.Runspace = $rs
            [void]$shadow.AddScript({
                    New-Module -Name RvToolModule -ScriptBlock {
                        function Connect-CMSite { param($SiteCode, $ProviderMachineName) throw 'the command of the tool module ran' }
                        Export-ModuleMember -Function Connect-CMSite
                    } | Import-Module -Global
                    (Get-Command -Name Connect-CMSite).ModuleName
                })
            @($shadow.Invoke())[0] | Should -BeExactly 'RvToolModule'
            $shadow.Dispose()
            $handle = Start-SuiteBgWork -Runspace $rs -ScriptBlock $script:worker -ArgumentList @('ABC', 'prov', "param(`$State) `$State['Result'] = 'done'", @()) -NoTimer
            Wait-Handle -Handle $handle
            [string]$handle.State['Error'] | Should -BeNullOrEmpty
            $handle.State['Result'] | Should -BeExactly 'done'
            $env:RV_CONNECT_CALLS | Should -BeExactly '1'
        }
        finally { Open-StubConnection; Remove-TestBgHandle -Handle $handle; $rs.Close(); $rs.Dispose() }
    }

    It 'makes no connection when Cancel was set before the worker started' {
        $rs = New-StubRunspace
        try {
            $gate = {
                param($State, $WorkerText, $WorkText)
                $State['Cancel'] = $true
                & ([scriptblock]::Create($WorkerText)) $State 'ABC' 'prov' $WorkText @()
            }
            $h = Start-SuiteBgWork -Runspace $rs -ScriptBlock $gate -ArgumentList $script:worker.ToString(), $script:work.ToString() -NoTimer
            Wait-Handle $h
            $h.State['Cancelled'] | Should -BeTrue
            $h.State['Result'] | Should -BeNullOrEmpty
            [int]$env:RV_CONNECT_CALLS | Should -Be 0
        }
        finally { $rs.Close(); $rs.Dispose() }
    }

    It 'connects when the provider is blank, and does not disconnect a connection for a blank provider' {
        $saved = $env:SUITE_CM_PROVIDER
        $env:SUITE_CM_PROVIDER = $null
        $rs = New-StubRunspace
        try {
            $h = Start-SuiteBgWork -Runspace $rs -ScriptBlock $script:worker -ArgumentList 'ABC', '', $script:work.ToString(), @() -NoTimer
            Wait-Handle $h
            $h.State['Result'] | Should -Be 'ran'
            [int]$env:RV_CONNECT_CALLS | Should -Be 1
            [int]$env:RV_DISCONNECT_CALLS | Should -Be 0
        }
        finally { $env:SUITE_CM_PROVIDER = $saved; $rs.Close(); $rs.Dispose() }
    }

    It 'reuses the connection for the call provider <Call> and SUITE_CM_PROVIDER <Variable>: <Reused>' -ForEach @(
        @{ Call = ''; Variable = 'other'; Reused = $false }
        @{ Call = ''; Variable = ' prov '; Reused = $true }
        @{ Call = ''; Variable = ''; Reused = $true }
        @{ Call = 'prov'; Variable = 'other'; Reused = $true }
        @{ Call = 'other'; Variable = 'prov'; Reused = $false }
    ) {
        $saved = $env:SUITE_CM_PROVIDER
        $rs = New-StubRunspace
        try {
            $env:SUITE_CM_PROVIDER = $Variable
            # The location of the runspace is on a drive with the name of the site, so that an open connection can be reused.
            $drive = [powershell]::Create()
            $drive.Runspace = $rs
            [void]$drive.AddScript({ param($Root) [void](New-PSDrive -Name ABC -PSProvider FileSystem -Root $Root -Scope Global); Set-Location -LiteralPath 'ABC:\' }).AddArgument([string]$TestDrive)
            [void]$drive.Invoke()
            $drive.Dispose()
            $h = Start-SuiteBgWork -Runspace $rs -ScriptBlock $script:worker -ArgumentList 'ABC', $Call, $script:work.ToString(), @() -NoTimer
            Wait-Handle $h
            $h.State['Result'] | Should -Be 'ran'
            $expected = $(if ($Reused) { 0 } else { 1 })
            [int]$env:RV_DISCONNECT_CALLS | Should -Be $expected
            [int]$env:RV_CONNECT_CALLS | Should -Be $expected
        }
        finally { $env:SUITE_CM_PROVIDER = $saved; $rs.Close(); $rs.Dispose() }
    }

    It 'connects again when the drive serves another server than the provider <Provider>: <Calls>' -ForEach @(
        @{ Provider = 'prov'; Serves = 'prov'; Calls = 0 }
        @{ Provider = 'prov'; Serves = 'other'; Calls = 1 }
        @{ Provider = ''; Serves = 'other'; Calls = 0 }
    ) {
        $saved = $env:SUITE_CM_PROVIDER
        $env:SUITE_CM_PROVIDER = $null
        $rs = New-StubRunspace
        try {
            $env:RV_DRIVE_PROVIDER = $Serves
            $drive = [powershell]::Create()
            $drive.Runspace = $rs
            [void]$drive.AddScript({ param($Root) [void](New-PSDrive -Name ABC -PSProvider FileSystem -Root $Root -Scope Global); Set-Location -LiteralPath 'ABC:\' }).AddArgument([string]$TestDrive)
            [void]$drive.Invoke()
            $drive.Dispose()
            $h = Start-SuiteBgWork -Runspace $rs -ScriptBlock $script:worker -ArgumentList 'ABC', $Provider, $script:work.ToString(), @() -NoTimer
            Wait-Handle $h
            $h.State['Result'] | Should -Be 'ran'
            [int]$env:RV_CONNECT_CALLS | Should -Be $Calls
        }
        finally { $env:SUITE_CM_PROVIDER = $saved; $env:RV_DRIVE_PROVIDER = $null; $rs.Close(); $rs.Dispose() }
    }

    It 'disconnects a connection of another provider when a provider is given' {
        $rs = New-StubRunspace
        try {
            $h = Start-SuiteBgWork -Runspace $rs -ScriptBlock $script:worker -ArgumentList 'ABC', 'other', $script:work.ToString(), @() -NoTimer
            Wait-Handle $h
            [int]$env:RV_DISCONNECT_CALLS | Should -Be 1
            $env:RV_CONNECT_PROVIDER | Should -Be 'other'
        }
        finally { $rs.Close(); $rs.Dispose() }
    }

    It 'does not run the work when the UI thread dropped it during the connection' {
        $rs = New-StubRunspace -Hold
        try {
            $h = Start-SuiteBgWork -Runspace $rs -ScriptBlock $script:worker -ArgumentList 'ABC', 'prov', $script:work.ToString(), @() -NoTimer
            $until = (Get-Date).AddSeconds(30)
            while (-not $h.State['Connecting'] -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 10 }
            $h.State['Connecting'] | Should -BeTrue
            # What Request-SuiteUiWorkCancel does under the lock, without the BeginStop: the connection still ends.
            [System.Threading.Monitor]::Enter($h.State['Gate'])
            try { $h.State['Cancel'] = $true; $h.State['Dropped'] = $true }
            finally { [System.Threading.Monitor]::Exit($h.State['Gate']) }
            # The connection ends after the drop, as in the case that this test names.
            Open-StubConnection
            Wait-Handle $h
            $h.State['Cancelled'] | Should -BeTrue
            $h.State['Result'] | Should -BeNullOrEmpty
        }
        finally { Open-StubConnection; $rs.Close(); $rs.Dispose() }
    }

    It 'takes no phase for a cancel that comes after the connection: the work runs to its next check' {
        $rs = New-StubRunspace
        try {
            $slow = {
                param($State)
                $State['Started'] = $true
                $until = (Get-Date).AddSeconds(20)
                while (-not $State['Cancel'] -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 20 }
                if ($State['Cancel']) { $State['Result'] = 'stopped by flag' }
                else { $State['Result'] = 'deadline expired without Cancel' }
            }
            $h = Start-SuiteBgWork -Runspace $rs -ScriptBlock $script:worker -ArgumentList 'ABC', 'prov', $slow.ToString(), @() -NoTimer
            $until = (Get-Date).AddSeconds(30)
            while (-not $h.State['Started'] -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 20 }
            $h.State['Started'] | Should -BeTrue -Because 'the write has to run before the Cancel'
            $h.State['Connecting'] | Should -BeFalse
            $ctx = @{
                Dialog = [pscustomobject]@{ }; Handle = $h; Runspace = $rs; ReadOnly = $false
                Button = [pscustomobject]@{ IsEnabled = $true }; Note = [pscustomobject]@{ Text = ''; Visibility = $null }
                CancelRequested = $false; Abandoned = $false; Finished = $false; NoSiteChange = $false
            }
            # The note of the dialog takes a Visibility value of WPF.
            Add-Type -AssemblyName PresentationCore, WindowsBase
            try { & (Get-Module SuiteCommon) { param($c) $script:SuiteUiWorkContext = $c; Request-SuiteUiWorkCancel } $ctx }
            finally { & (Get-Module SuiteCommon) { $script:SuiteUiWorkContext = $null } }
            $ctx.CancelRequested | Should -BeTrue
            $ctx.Abandoned | Should -BeFalse
            $ctx.Button.IsEnabled | Should -BeFalse
            Wait-Handle $h
            $h.State['Dropped'] | Should -BeNullOrEmpty
            $h.State['Result'] | Should -Be 'stopped by flag'
        }
        finally { Open-StubConnection; $rs.Close(); $rs.Dispose() }
    }
}

Describe 'Request-SuiteUiWorkCancel during the connection' {
    BeforeAll {
        $script:worker = & (Get-Module SuiteCommon) { Get-SuiteUiWorkScript }
        $script:work = { param($State) $State['Result'] = 'ran' }
    }

    It 'drops a write at once, marks that the site was not changed, and the work never starts' {
        $rs = New-StubRunspace -Hold
        try {
            $h = Start-SuiteBgWork -Runspace $rs -ScriptBlock $script:worker -ArgumentList 'ABC', 'prov', $script:work.ToString(), @() -NoTimer
            $until = (Get-Date).AddSeconds(30)
            while (-not $h.State['Connecting'] -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 10 }
            $h.State['Connecting'] | Should -BeTrue
            $ctx = @{
                Dialog = [pscustomobject]@{ }; Handle = $h; Runspace = $rs; ReadOnly = $false
                CancelRequested = $false; Abandoned = $false; Finished = $false; NoSiteChange = $false
            }
            & (Get-Module SuiteCommon) { param($c) $script:SuiteUiWorkContext = $c; Request-SuiteUiWorkCancel -FromClosing } $ctx
            $ctx.Abandoned | Should -BeTrue
            $ctx.NoSiteChange | Should -BeTrue
            $ctx.Finished | Should -BeTrue
            $h.Discarded | Should -BeTrue
            $h.State['Dropped'] | Should -BeTrue
            # The held connection ends after the drop. The work must not start.
            Open-StubConnection
            $until = (Get-Date).AddSeconds(30)
            while ([string]$h.PowerShell.InvocationStateInfo.State -notin 'Stopped', 'Completed', 'Failed' -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 50 }
            $h.State['Result'] | Should -BeNullOrEmpty
        }
        finally {
            & (Get-Module SuiteCommon) { $script:SuiteUiWorkContext = $null }
            Open-StubConnection
            try { $rs.Dispose() } catch { $null = $_ }
        }
    }
}

Describe 'The text of a stream error' {
    It 'is the message of the error' {
        $rec = New-Object System.Management.Automation.ErrorRecord ((New-Object System.Exception 'boom'), 'id', 'NotSpecified', $null)
        & (Get-Module SuiteCommon) { param($r) Get-SuiteStreamErrorText -ErrorRecord $r } $rec | Should -Be 'boom'
    }

    It 'is never empty for an error with an empty message' {
        $rec = New-Object System.Management.Automation.ErrorRecord ((New-Object System.Exception ''), 'id', 'NotSpecified', $null)
        $text = & (Get-Module SuiteCommon) { param($r) Get-SuiteStreamErrorText -ErrorRecord $r } $rec
        $text | Should -Not -BeNullOrEmpty
        [string]::IsNullOrWhiteSpace($text) | Should -BeFalse
    }

    It 'falls back to a fixed text when the record has no text at all' {
        $rec = New-Object System.Management.Automation.ErrorRecord ((New-Object System.Exception ' '), 'id', 'NotSpecified', $null)
        $text = & (Get-Module SuiteCommon) { param($r) Get-SuiteStreamErrorText -ErrorRecord $r } $rec
        [string]::IsNullOrWhiteSpace($text) | Should -BeFalse
    }

    It 'is set as Error by the worker for a Write-Error with an empty message' {
        $rs = New-SuiteBgRunspace -ModulePath $script:manifest
        try {
            $work = { param($State) $State['Result'] = 'one'; Write-Error -Exception (New-Object System.Exception '') -ErrorAction Continue }
            $h = Start-SuiteBgWork -Runspace $rs -ScriptBlock $work -NoTimer
            Wait-Handle $h
            ($null -ne $h.State['StreamError']) | Should -BeTrue
            $h.State['StreamErrorCount'] | Should -Be 1
            $text = & (Get-Module SuiteCommon) { param($r) Get-SuiteStreamErrorText -ErrorRecord $r } $h.State['StreamError']
            [string]::IsNullOrWhiteSpace($text) | Should -BeFalse
        }
        finally { $rs.Close(); $rs.Dispose() }
    }
}

Describe 'Abandoned pipelines' {
    It 'removes a pipeline that never started from the graveyard' {
        $ps = [powershell]::Create()
        [string]$ps.InvocationStateInfo.State | Should -Be 'NotStarted'
        $yard = @(Stop-SuiteBgWork -PowerShell $ps)
        $yard.Count | Should -Be 0
        Test-PipelineDisposed $ps | Should -BeTrue -Because 'the pipeline that never started is disposed'
    }

    It 'are disposed after they have stopped' {
        $rs = [runspacefactory]::CreateRunspace()
        $rs.Open()
        try {
            $ps = [powershell]::Create()
            $ps.Runspace = $rs
            [void]$ps.AddScript({ Start-Sleep -Seconds 30 })
            [void]$ps.BeginInvoke()
            $until = (Get-Date).AddSeconds(10)
            while ([string]$ps.InvocationStateInfo.State -ne 'Running' -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 20 }
            $yard = @(Stop-SuiteBgWork -PowerShell $ps)
            $until = (Get-Date).AddSeconds(30)
            while ($yard.Count -gt 0 -and (Get-Date) -lt $until) {
                Start-Sleep -Milliseconds 100
                $yard = @(Stop-SuiteBgWork -Graveyard $yard)
            }
            $yard.Count | Should -Be 0
            Test-PipelineDisposed $ps | Should -BeTrue -Because 'the stopped pipeline is disposed'
        }
        finally { $rs.Close(); $rs.Dispose() }
    }
}
