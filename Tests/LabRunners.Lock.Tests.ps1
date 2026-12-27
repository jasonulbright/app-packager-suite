#requires -Module Pester
<#
.SYNOPSIS
    Guard for the lab window runner: it must take the exclusive lock on the lab computer before it opens any window,
    refresh the lock while the run goes, release it in a finally block, and fail a run that leaves stray processes.
    Two window runs on the one desktop corrupt each other, so a runner without the lock is a defect.
#>

BeforeAll {
    $script:Path = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\Run-VisibleProbe.ps1'
    $script:Text = Get-Content -LiteralPath $script:Path -Raw
    $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Path, [ref]$null, [ref]$null)
}

Describe 'Run-VisibleProbe lab lock' {
    It 'names the shared lock file of the guide captures' {
        $script:Text.Contains('C:\guide\capture.lock') | Should -BeTrue
    }

    It 'takes the lock before the first scheduled task is registered or started' {
        $lock = $script:Text.IndexOf('$haveLock = $true')
        $task = $script:Text.IndexOf('Register-ScheduledTask')
        $lock | Should -BeGreaterThan 0
        $task | Should -BeGreaterThan $lock
    }

    It 'copies the repo and starts the run only after the lock' {
        $lock = $script:Text.IndexOf('$haveLock = $true')
        $copy = $script:Text.IndexOf('Copy-Item -LiteralPath $i.FullName')
        $copy | Should -BeGreaterThan $lock
    }

    It 'never removes the lock of another owner, and refreshes only its own lock while the run goes' {
        $lib = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\LabHarness.Common.ps1') -Raw
        $lib | Should -Not -Match 'StaleMinutes|''stale'''
        $script:Text | Should -Match 'Get-LockDecision'
        $script:Text | Should -Not -Match 'the stale lab lock|TotalMinutes -gt \d'
        $script:Text | Should -Match '\$lockNotes'
        $script:Text | Should -Match '\$held -ne \$token\)\) \{ return \$false \}\s+if \(\$held -eq \$token\)'
        ([regex]::Matches($script:Text, 'LastWriteTime = Get-Date')).Count | Should -Be 1
    }

    It 'ends the run when the lock is lost, and leaves the task to a new holder of the same name' {
        $script:Text | Should -Match 'if \(-not \$own\) \{ \$lockLost = \$true; \$failure = ''FAIL: the capture lock is lost'
        $script:Text | Should -Match 'if \(\$taskIsOwn\)'
        $script:Text | Should -Match '-notlike "\$leaf\|\*"'
    }

    It 'removes the lock file in a finally block' {
        $finals = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $n.Finally }, $true))
        @($finals | Where-Object { $_.Finally.Extent.Text -match 'Remove-Item -LiteralPath \$path' }).Count | Should -BeGreaterThan 0
    }

    It 'ends the left-over processes of its own ledger before the run and fails a run that leaves any behind' {
        $script:Text | Should -Match '\.pids'
        $script:Text | Should -Not -Match 'CommandLine'
        $script:Text | Should -Match 'left \$\(\$stray\.Count\) stray process'
    }

    It 'never signs out, locks, disconnects or restarts the lab session' {
        $script:Text | Should -Not -Match '(?i)logoff|shutdown|Restart-Computer|tsdiscon|LockWorkStation'
    }
}

Describe 'Run-VisibleProbe remote watchdog' {
    It 'starts the command through a launcher on the lab computer, so a dead runner cannot leave a run unwatched' {
        $script:Text | Should -Match '-File `"\$c\\\.launch\.ps1`"'
        $script:Text | Should -Match 'Wait-JobRun -Run \$run -Minutes \{MIN\} -QuietMinutes \{QUIET\}'
        $script:Text.Contains('remote watchdog') | Should -BeTrue
    }

    It 'ends a run after the total time or after the quiet time, and writes the done flag after the job is closed' {
        $script:Text.Contains('the run did not finish in {MIN} minutes') | Should -BeTrue
        $script:Text.Contains('no output for {QUIET} minutes') | Should -BeTrue
        $launch = $script:Text.IndexOf('$launchTemplate = @')
        $stop = $script:Text.IndexOf('Stop-JobProcess -Run $run', $launch)
        $done = $script:Text.IndexOf('Set-Content -LiteralPath "$c\.done"', $launch)
        $stop | Should -BeGreaterThan $launch
        $done | Should -BeGreaterThan $stop
    }

    It 'reports a run that the watchdog ended as a failure' {
        $script:Text | Should -Match '\^FAIL: \(preflight\|remote watchdog\)'
    }
}

Describe 'Run-VisibleProbe stray check' {
    It 'takes the stray list from the job of the run, so the launcher itself is never counted' {
        $script:Text | Should -Match '\$result\.Stray'
        $script:Text.Contains('$c\.stray') | Should -BeTrue
    }
}

Describe 'Run-VisibleProbe lock format' {
    BeforeAll {
        # The format check lives in the shared library: owner|pid|start time. The runner decides with Get-LockDecision.
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\LabHarness.Common.ps1')
    }

    It 'knows the pattern of its own lock text' {
        ConvertFrom-LockText -Text 'dt-f|22440|2026-11-15T01:27:34' | Should -Not -BeNullOrEmpty
        ConvertFrom-LockText -Text 'pester|1|2026-11-15T01:27:34' | Should -Not -BeNullOrEmpty
    }

    It 'treats every other lock text as unknown, never as free' -ForEach @(
        @{ Text = '' }
        @{ Text = 'claude-apd-labcheck' }
        @{ Text = '{"owner":"claude-apd-labcheck","pid":4120}' }
        @{ Text = 'owner=claude-apd-labcheck pid=4120 start=2026-11-15T01:27:34' }
        @{ Text = 'dt-f|abc|2026-11-15T01:27:34' }
        @{ Text = '|22440|2026-11-15T01:27:34' }
    ) {
        Get-LockDecision -Text $Text | Should -Be 'unknown'
    }

    It 'blocks on an unknown lock: it reports it, waits, fails with nothing started at the end of the wait and does not remove the lock' {
        $script:Text.Contains("(Get-LockDecision -Text `$heldText) -eq 'unknown'") | Should -BeTrue
        $script:Text.Contains('Nothing was started') | Should -BeTrue
        $script:Text.Contains('Waiting; the lock is not removed') | Should -BeTrue
        # The one removal of the lock is the release of the own lock.
        ([regex]::Matches($script:Text, 'Remove-Item -LiteralPath \$path')).Count | Should -Be 1
        $script:Text | Should -Match '-eq \$token\) \{ Remove-Item -LiteralPath \$path'
    }
}
Describe 'Run-VisibleProbe hardening (Q-118)' {
    It 'creates the lock file with its text in one step, so a waiting run never reads an empty lock' {
        $script:Text | Should -Match '\[IO\.File\]::Move\(\$tmp, \$path\)'
    }

    It 'writes who holds the lock to the output of a waiting run' {
        $script:Text | Should -Match 'Format-LockHolder'
        $script:Text | Should -Match 'LOCK: waiting'
    }

    It 'sweeps every ledger under C:\guide after it took the lock and before it copies the repo' {
        $lock = $script:Text.IndexOf('$haveLock = $true')
        $sweep = $script:Text.IndexOf('Get-LedgerPath')
        $copy = $script:Text.IndexOf('Copy-Item -LiteralPath $i.FullName')
        $sweep | Should -BeGreaterThan $lock
        $copy | Should -BeGreaterThan $sweep
    }

    It 'records a HARNESS snapshot at the start and at the end of the run and refuses to start on a desktop with stray app windows' {
        $script:Text | Should -Match "Write-RunSnapshot -Phase 'start'"
        $script:Text | Should -Match "Write-RunSnapshot -Phase 'end'"
        $script:Text | Should -Match 'FAIL: preflight'
        $cmd = $script:Text.IndexOf('& { {CMD} }')
        $script:Text.IndexOf("Phase 'start'") | Should -BeLessThan $cmd
        $script:Text.IndexOf('Test-DesktopClean -Close') | Should -BeLessThan $cmd
    }

    It 'closes the windows that the run left open and reports them' {
        $script:Text | Should -Match 'WARN: leak'
        $script:Text | Should -Match 'Close-AppWindow'
    }

    It 'ends the run in the finally block before it releases the lock, and cleans up only a run that took the lock' {
        $fin = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $n.Finally -and $n.Finally.Extent.Text -match 'Releasing the lab lock' }, $true))
        $fin.Count | Should -Be 1
        $t = $fin[0].Finally.Extent.Text
        $t | Should -Match 'if \(\$haveLock\)'
        $t.IndexOf('$endRun') | Should -BeGreaterThan 0
        $t.IndexOf('$endRun') | Should -BeLessThan $t.IndexOf('Releasing the lab lock')
        $t.IndexOf('Stop-ScheduledTask') | Should -BeGreaterThan 0
        $t.IndexOf('Unregister-ScheduledTask') | Should -BeLessThan $t.IndexOf('Releasing the lab lock')
    }
}

Describe 'Run-VisibleProbe run folder layout (Q-233)' {
    It 'copies the repo to the app folder of a run folder under C:\guide\runs and keeps the harness files in the run folder beside it' {
        $script:Text | Should -Match ([regex]::Escape('C:\guide\runs\{0}-{1}'))
        $script:Text | Should -Match ([regex]::Escape('$dest = "$runRoot\app"'))
        $script:Text | Should -Match ([regex]::Escape('$ctl = "$runRoot\run"'))
    }

    It 'writes no harness file into the copied tree' {
        # Every file name of the harness is built from the run folder ($c in the scripts of the run, $ctl here), never from the folder of the tree ($d, $dest).
        $names = '\.wrap\.log', '\.wrap\.ps1', '\.launch\.ps1', '\.out\.txt', '\.harness\.ps1', '\.job\.ps1', '\.pids', '\.stop', '\.done', '\.stray'
        foreach ($n in $names) {
            $script:Text | Should -Not -Match ('\$(d|dest)\\' + $n) -Because "$n must not be written under the copied tree"
            $script:Text | Should -Not -Match ('\$\{?(d|dest)\}?\\' + $n)
        }
        $script:Text | Should -Match '"\$c\\\.wrap\.log"'
        $script:Text | Should -Match '"\$c\\\.out\.txt"'
    }

    It 'ends the run through the ledger in the run folder and removes the whole run folder' {
        $script:Text | Should -Match '-ArgumentList \$harnessText, \$ctl'
        $script:Text | Should -Not -Match '-ArgumentList \$harnessText, \$dest'
        $script:Text | Should -Match '-ArgumentList \$runRoot, \$task'
    }

    It 'writes no dot file under the folder of the tree in either template, once the folders are filled in' {
        $text = $script:Text -replace "`r`n", "`n"
        foreach ($name in 'wrapTemplate', 'launchTemplate') {
            $m = [regex]::Match($text, "(?s)\`$$name = @'`n(?<body>.*?)`n'@")
            $m.Success | Should -BeTrue
            $body = $m.Groups['body'].Value
            # The variables $d (tree) and $c (run folder) are set from {DIR} and {CTL}. A dot file is built from $c only.
            $body | Should -Match "\`$d = '\{DIR\}'"
            $body | Should -Match "\`$c = '\{CTL\}'"
            @([regex]::Matches($body, '\$d\\\.')).Count | Should -Be 0
        }
    }

    It 'removes only ended folders of this harness that are older than one day' {
        $script:Text | Should -Match 'AddDays\(-1\)'
        $script:Text | Should -Match "run\\\.done"
    }
}

Describe 'Run-VisibleProbe leaves a foreign lock alone' {
    BeforeAll {
        $try = $script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $n.Finally -and $n.Finally.Extent.Text -match 'Releasing the lab lock' }, $true) | Select-Object -First 1
        $script:Try = $try
        # The remote blocks of the runner, run here against a lock file in TestDrive.
        $script:PollBlock = $try.Body.Find({ param($n) $n -is [System.Management.Automation.Language.ScriptBlockExpressionAst] -and $n.Extent.Text -match 'LastWriteTime = Get-Date' }, $true).ScriptBlock.GetScriptBlock()
        $script:ReleaseNode = $try.Finally.Find({ param($n) $n -is [System.Management.Automation.Language.ScriptBlockExpressionAst] -and $n.Extent.Text -match 'Remove-Item -LiteralPath \$path' }, $true)
        $script:ReleaseBlock = $script:ReleaseNode.ScriptBlock.GetScriptBlock()
        $script:Own = 'this-copy|1|2026-01-01T00:00:00'
        $script:Foreign = 'another-copy|2|2026-01-01T00:00:00'
        $script:Old = [datetime]'2026-01-01T12:00:00'
        function Set-TestLock([string]$Text) {
            $file = Join-Path $TestDrive 'capture.lock'
            Set-Content -LiteralPath $file -Value $Text
            (Get-Item -LiteralPath $file).LastWriteTime = $script:Old
            $file
        }
    }

    It 'leaves the content and the write time of a foreign lock in the poll' {
        $file = Set-TestLock $script:Foreign
        $before = [IO.File]::ReadAllText($file)
        & $script:PollBlock $file $script:Own | Should -BeFalse
        [IO.File]::ReadAllText($file) | Should -BeExactly $before
        (Get-Item -LiteralPath $file).LastWriteTime | Should -Be $script:Old
    }

    It 'refreshes its own lock in the poll and keeps its content' {
        $file = Set-TestLock $script:Own
        $before = [IO.File]::ReadAllText($file)
        & $script:PollBlock $file $script:Own | Should -BeTrue
        [IO.File]::ReadAllText($file) | Should -BeExactly $before
        (Get-Item -LiteralPath $file).LastWriteTime | Should -BeGreaterThan $script:Old
    }

    It 'does not count one failed lock read as a lost lock' {
        $file = Set-TestLock $script:Own
        $handle = [IO.File]::Open($file, 'Open', 'ReadWrite', 'None')
        try { & $script:PollBlock $file $script:Own | Should -BeTrue }
        finally { $handle.Close() }
    }

    It 'leaves a foreign lock in the release, content and write time unchanged' {
        $file = Set-TestLock $script:Foreign
        $before = [IO.File]::ReadAllText($file)
        & $script:ReleaseBlock $file $script:Own
        [IO.File]::ReadAllText($file) | Should -BeExactly $before
        (Get-Item -LiteralPath $file).LastWriteTime | Should -Be $script:Old
    }

    It 'reads a removed lock file without an error, so that the task of the run is removed' {
        $node = $script:Try.Finally.Find({ param($n) $n -is [System.Management.Automation.Language.ScriptBlockExpressionAst] -and $n.Extent.Text -match '-notlike "\$leaf\|\*"' }, $true)
        $block = $node.ScriptBlock.GetScriptBlock()
        & { $ErrorActionPreference = 'Stop'; & $block (Join-Path $TestDrive 'removed.lock') 'this-copy' } | Should -BeTrue
    }

    It 'removes its own lock in the release' {
        $file = Set-TestLock $script:Own
        & $script:ReleaseBlock $file $script:Own
        Test-Path -LiteralPath $file | Should -BeFalse
    }

    It 'runs the release whatever the lock flag says' {
        for ($parent = $script:ReleaseNode.Parent; $parent; $parent = $parent.Parent) {
            if ($parent -is [System.Management.Automation.Language.IfStatementAst]) { ($parent.Clauses | ForEach-Object { $_.Item1.Extent.Text }) -join ' ' | Should -Not -Match 'haveLock' }
        }
    }

    It 'cleans up the run only under the condition $haveLock' {
        $guards = @($script:Try.Finally.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '$haveLock' }, $true))
        $outside = $script:Try.Finally.Extent.Text
        $outside | Should -Match 'Unregister-ScheduledTask'
        foreach ($g in $guards) { $outside = $outside.Replace($g.Extent.Text, '') }
        $outside | Should -Not -Match 'Stop-ScheduledTask|Unregister-ScheduledTask|\$endRun|Remove-Item \$d\b'
    }

    It 'compares the token before it registers the scheduled task' {
        $script:Text | Should -Match '\.Trim\(\) -ne \$token\) \{ throw ''The capture lock is lost\.'' \}\s+Register-ScheduledTask'
    }
}
