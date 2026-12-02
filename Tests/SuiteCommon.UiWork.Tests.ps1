#requires -Module Pester
<#
.SYNOPSIS
    Tests for Invoke-SuiteUiWork: a site action runs in a background runspace behind a modal dialog with Cancel.
.DESCRIPTION
    The headless tests drive the worker script with Start-SuiteBgWork. The window tests open a window off screen and run
    only with SUITE_ALLOW_WINDOW_TESTS=1.
#>

BeforeDiscovery {
    $script:AllowWindows = ($env:SUITE_ALLOW_WINDOW_TESTS -eq '1')
}

BeforeAll {
    Get-Module SuiteCommon | Remove-Module -Force -ErrorAction SilentlyContinue
    $script:root = Split-Path $PSScriptRoot -Parent
    $script:manifest = Join-Path $script:root 'SuiteCommon\SuiteCommon.psd1'
    Import-Module $script:manifest -Force -ErrorAction Stop

    function Wait-Handle {
        param($Handle, [int]$TimeoutSec = 30)
        $until = (Get-Date).AddSeconds($TimeoutSec)
        while (-not (Receive-SuiteBgWork -Handle $Handle)) {
            if ((Get-Date) -gt $until) { throw 'The background work did not end.' }
            Start-Sleep -Milliseconds 50
        }
    }
}

AfterAll {
    Get-Module SuiteCommon | Remove-Module -Force -ErrorAction SilentlyContinue
}

Describe 'The helpers of a worker' {
    It 'accept no state, so that a worker function also runs in a test' {
        { Add-SuiteWorkItem -State $null -Item 'x' } | Should -Not -Throw
        Test-SuiteWorkCancel -State $null | Should -BeFalse
    }

    It 'queue an item and read the cancel flag' {
        $state = @{ Queue = New-Object System.Collections.Queue; Cancel = $false }
        Add-SuiteWorkItem -State $state -Item 'line 1'
        $state.Queue.Dequeue() | Should -Be 'line 1'
        Test-SuiteWorkCancel -State $state | Should -BeFalse
        $state.Cancel = $true
        Test-SuiteWorkCancel -State $state | Should -BeTrue
    }
}

Describe 'The worker script of Invoke-SuiteUiWork' {
    BeforeAll {
        $script:rs = New-SuiteBgRunspace -ModulePath $script:manifest
        $script:worker = & (Get-Module SuiteCommon) { Get-SuiteUiWorkScript }
    }
    AfterAll { $script:rs.Close(); $script:rs.Dispose() }

    It 'runs the work of the caller with its arguments and keeps the result' {
        $work = { param($State, $A, $B) $State['Result'] = '{0}|{1}' -f $A, ($B -join ',') }
        $h = Start-SuiteBgWork -Runspace $script:rs -ScriptBlock $script:worker -ArgumentList '', '', $work.ToString(), @('x', @('y', 'z')) -NoTimer
        Wait-Handle $h
        $h.State['Result'] | Should -Be 'x|y,z'
        $h.State['Error'] | Should -BeNullOrEmpty
    }

    It 'keeps the error record of a work that failed, and the result that was set before the failure' {
        $work = { param($State) $State['Result'] = 'step 1 done'; throw 'step 2 failed' }
        $h = Start-SuiteBgWork -Runspace $script:rs -ScriptBlock $script:worker -ArgumentList '', '', $work.ToString(), @() -NoTimer
        Wait-Handle $h
        $h.State['Error'] | Should -Be 'step 2 failed'
        [string]$h.State['ErrorRecord'] | Should -Be 'step 2 failed'
        $h.State['Result'] | Should -Be 'step 1 done'
    }

    It 'starts no work when Cancel was set before the first step' {
        # The gate sets Cancel and then runs the worker script, as a Cancel during the connect does.
        $gate = {
            param($State, $WorkerText, $WorkText)
            $State['Cancel'] = $true
            & ([scriptblock]::Create($WorkerText)) $State '' '' $WorkText @()
        }
        $work = { param($State) $State['Result'] = 'ran' }
        $h = Start-SuiteBgWork -Runspace $script:rs -ScriptBlock $gate -ArgumentList $script:worker.ToString(), $work.ToString() -NoTimer
        Wait-Handle $h
        $h.State['Result'] | Should -BeNullOrEmpty
        $h.State['Cancelled'] | Should -BeTrue
    }
}

Describe 'Invoke-SuiteUiWork in a window' -Skip:(-not $script:AllowWindows) {
    BeforeAll {
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms
        foreach ($dll in 'Microsoft.Xaml.Behaviors.dll', 'ControlzEx.dll', 'MahApps.Metro.dll') { [void][System.Reflection.Assembly]::LoadFrom((Join-Path $script:root "Lib\$dll")) }
        [xml]$x = '<Controls:MetroWindow xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:Controls="clr-namespace:MahApps.Metro.Controls;assembly=MahApps.Metro" Width="600" Height="400" Left="-32000" Top="-32000" WindowStartupLocation="Manual"/>'
        $script:owner = [System.Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $x))
        $script:owner.Show()
        $script:rs = New-SuiteBgRunspace -ModulePath $script:manifest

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

        # Selects Cancel in the open work dialog, and counts the ticks of the UI thread. With -Signal the click waits
        # until the worker has set that key of its state (the worker is inside its read or step), at most -TimeoutMs.
        # When the signal does not come, the click still happens, so that the call ends, and signalTimedOut is set for
        # the test to fail on. Without -Signal the click comes after -AfterMs.
        function Start-CancelClick {
            param([int]$AfterMs = 600000, [string]$Signal, [int]$TimeoutMs = 30000)
            $script:clickAt = (Get-Date).AddMilliseconds($AfterMs)
            $script:clickDeadline = (Get-Date).AddMilliseconds($TimeoutMs)
            $script:clickSignal = $Signal
            $script:clickDone = $false
            $script:signalTimedOut = $false
            $script:clickPipeline = $null
            $script:noteAfterClick = ''
            $t = New-Object System.Windows.Threading.DispatcherTimer
            $t.Interval = [TimeSpan]::FromMilliseconds(100)
            $t.Add_Tick({
                    $script:ticks++
                    if ($script:clickDone -or $script:owner.OwnedWindows.Count -eq 0) { return }
                    $ctx = & (Get-Module SuiteCommon) { $script:SuiteUiWorkContext }
                    if ($script:clickSignal) {
                        if (-not $ctx) { return }
                        if (-not $ctx.Handle.State[$script:clickSignal]) {
                            if ((Get-Date) -lt $script:clickDeadline) { return }
                            $script:signalTimedOut = $true
                        }
                    }
                    elseif ((Get-Date) -lt $script:clickAt) { return }
                    $script:clickDone = $true
                    if ($ctx) { $script:clickPipeline = $ctx.Handle.PowerShell }
                    $d = $script:owner.OwnedWindows[0]
                    $d.FindName('btnCancel').RaiseEvent([System.Windows.RoutedEventArgs]::new([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))
                    $script:noteAfterClick = [string]$d.FindName('txtNote').Text
                })
            $t.Start()
            return $t
        }
    }
    AfterAll {
        if ($script:rs) { $script:rs.Dispose() }
        if ($script:owner) { $script:owner.Close() }
    }

    It 'returns the result, passes the queued items to the window and keeps the UI thread free' {
        $script:ticks = 0
        $script:items = New-Object System.Collections.Generic.List[string]
        $t = Start-CancelClick
        try {
            $r = Invoke-SuiteUiWork -Owner $script:owner -Runspace $script:rs -OnItem { param($i) $script:items.Add([string]$i) } -ScriptBlock {
                param($State)
                Add-SuiteWorkItem -State $State -Item 'one'
                Start-Sleep -Seconds 2
                Add-SuiteWorkItem -State $State -Item 'two'
                $State['Result'] = 42
            }
        }
        finally { $t.Stop() }
        $r.Result | Should -Be 42
        $r.Error | Should -BeNullOrEmpty
        $r.CancelRequested | Should -BeFalse
        $script:items -join ',' | Should -Be 'one,two'
        $script:ticks | Should -BeGreaterThan 5 -Because 'the UI thread must run its timers while the work runs'
        $script:owner.OwnedWindows.Count | Should -Be 0
    }

    It 'lets a write finish its step after Cancel, starts no further step and reports what was done' {
        $t = Start-CancelClick -Signal 'Entered'
        try {
            $r = Invoke-SuiteUiWork -Owner $script:owner -Runspace $script:rs -ScriptBlock {
                param($State)
                $State['Entered'] = $true
                $done = @()
                foreach ($step in 1..5) {
                    if (Test-SuiteWorkCancel -State $State) { break }
                    Start-Sleep -Milliseconds 1500
                    $done += $step
                    $State['Result'] = $done
                }
            }
        }
        finally { $t.Stop() }
        $script:signalTimedOut | Should -BeFalse -Because 'the worker never entered its first step'
        $r.CancelRequested | Should -BeTrue
        $r.Abandoned | Should -BeFalse
        @($r.Result).Count | Should -Be 1 -Because 'the running step finishes and the next one does not start'
        $script:noteAfterClick | Should -Match 'Cancel requested'
        $script:rs.RunspaceStateInfo.State | Should -Be 'Opened'
    }

    It 'drops read-only work at once after Cancel and closes the runspace' {
        $own = New-SuiteBgRunspace -ModulePath $script:manifest
        $t = Start-CancelClick -Signal 'Entered'
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try { $r = Invoke-SuiteUiWork -Owner $script:owner -Runspace $own -ReadOnly -ScriptBlock { param($State) $State['Entered'] = $true; Start-Sleep -Seconds 20; $State['Result'] = 'late' } }
        finally { $t.Stop() }
        $script:signalTimedOut | Should -BeFalse -Because 'the worker never entered the read'
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 15
        $r.Abandoned | Should -BeTrue
        $r.CancelRequested | Should -BeTrue
        $r.Result | Should -BeNullOrEmpty
        $own.RunspaceStateInfo.State | Should -Not -Be 'Opened'
    }

    It 'returns the error of a work that failed' {
        $r = Invoke-SuiteUiWork -Owner $script:owner -Runspace $script:rs -ScriptBlock { throw 'the site said no' }
        $r.Error | Should -Be 'the site said no'
    }

    It 'returns a non-terminating error of the work together with the partial result' {
        $r = Invoke-SuiteUiWork -Owner $script:owner -Runspace $script:rs -ScriptBlock { param($State) $State['Result'] = 'step 1 done'; Write-Error 'second write failed' -ErrorAction Continue }
        $r.Result | Should -Be 'step 1 done'
        $r.Error | Should -Be 'second write failed'
        [string]$r.ErrorRecord | Should -Be 'second write failed'
        $r.StreamErrorCount | Should -Be 1
    }

    It 'does not stop the work at an error that it writes under -ErrorAction Continue' {
        $r = Invoke-SuiteUiWork -Owner $script:owner -Runspace $script:rs -ScriptBlock { param($State) Write-Error 'first' -ErrorAction Continue; $State['Result'] = 'step 2 ran'; Write-Error 'second' -ErrorAction Continue }
        $r.Result | Should -Be 'step 2 ran'
        $r.Error | Should -Be 'first'
        $r.StreamErrorCount | Should -Be 2
        $r.CancelRequested | Should -BeFalse
    }

    It 'shows the message of the call from the start and parks the dropped pipeline for disposal' {
        $own = New-SuiteBgRunspace -ModulePath $script:manifest
        $t = Start-CancelClick -Signal 'Entered'
        try { $r = Invoke-SuiteUiWork -Owner $script:owner -Runspace $own -ReadOnly -Message 'Reading the pilot ring...' -ScriptBlock { param($State) $State['Entered'] = $true; Start-Sleep -Seconds 20 } }
        finally { $t.Stop() }
        $script:signalTimedOut | Should -BeFalse -Because 'the worker never entered the read'
        $r.Abandoned | Should -BeTrue
        $r.State['Progress'] | Should -Be 'Reading the pilot ring...'
        $yard = @(& (Get-Module SuiteCommon) { $script:SuiteUiWorkYard })
        $deadline = (Get-Date).AddSeconds(20)
        while ($yard.Count -gt 0 -and (Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 200
            $yard = @(& (Get-Module SuiteCommon) { $script:SuiteUiWorkYard = @(Stop-SuiteBgWork -Graveyard $script:SuiteUiWorkYard); $script:SuiteUiWorkYard })
        }
        $yard.Count | Should -Be 0 -Because 'the stopped pipeline is disposed'
        $script:clickPipeline | Should -Not -BeNullOrEmpty
        Test-PipelineDisposed $script:clickPipeline | Should -BeTrue -Because 'the original pipeline of the dropped work is disposed'
    }
}

Describe 'SuiteCommon defines and exports each function once' {
    BeforeAll { $script:Source = Join-Path (Split-Path -Parent $PSScriptRoot) 'SuiteCommon' }

    It 'defines no function twice' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Source 'SuiteCommon.psm1'), [ref]$null, [ref]$null)
        # The top level of the module only: a local helper of two functions can have one name.
        $names = @($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Name })
        $names.Count | Should -BeGreaterThan 50
        @($names | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name }) | Should -BeNullOrEmpty
    }

    It 'exports no function twice' {
        $exports = @((Import-PowerShellDataFile -LiteralPath (Join-Path $script:Source 'SuiteCommon.psd1')).FunctionsToExport)
        $exports.Count | Should -BeGreaterThan 50
        @($exports | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name }) | Should -BeNullOrEmpty
    }
}
