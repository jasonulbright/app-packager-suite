#requires -Module Pester
<#
.SYNOPSIS
    Headless tests for the background-work lifecycle helpers: runspace
    creation with module pre-import, BeginStop + graveyard reaping, and
    async close.
#>

BeforeAll {
    Get-Module SuiteCommon | Remove-Module -Force -ErrorAction SilentlyContinue
    $script:manifest = Join-Path (Split-Path $PSScriptRoot -Parent) 'SuiteCommon\SuiteCommon.psd1'
    Import-Module $script:manifest -Force -ErrorAction Stop

    # The close runs on another thread. Wait bounded, then dispose.
    function Complete-RunspaceClose {
        param($Runspace, [int]$TimeoutSec = 10)
        if (-not $Runspace) { return }
        $deadline = (Get-Date).AddSeconds($TimeoutSec)
        while ($Runspace.RunspaceStateInfo.State -notin @('Closed', 'Broken') -and (Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 100
        }
        try { $Runspace.Dispose() } catch { $null = $_ }
    }
}

AfterAll {
    Get-Module SuiteCommon | Remove-Module -Force -ErrorAction SilentlyContinue
}

Describe 'New-SuiteBgRunspace' {

    It 'opens an STA runspace with the tool module pre-imported' {
        $rs = New-SuiteBgRunspace -ModulePath $script:manifest
        try {
            $rs.RunspaceStateInfo.State | Should -Be 'Opened'
            $rs.ApartmentState | Should -Be 'STA'
            $ps = [powershell]::Create()
            $ps.Runspace = $rs
            $ver = $ps.AddScript({ Get-SuiteCommonVersion }).Invoke() | Select-Object -First 1
            $ps.Dispose()
            $ver | Should -Be ([string](Import-PowerShellDataFile $script:manifest).ModuleVersion) -Because 'the bootstrap import must make module functions resolvable'
        } finally {
            $rs.Close(); $rs.Dispose()
        }
    }
}

Describe 'New-SuiteBgRunspace failure surfacing' {

    It 'names the real bootstrap failure, logs it, and throws instead of returning a broken runspace' {
        $log = Join-Path $TestDrive 'bginit.log'
        Initialize-Logging -LogPath $log
        { New-SuiteBgRunspace -ModulePath (Join-Path $TestDrive 'no-such-module.psd1') 6>$null } | Should -Throw '*no-such-module*'
        $content = Get-Content $log -Raw
        $content | Should -Match 'Background runspace initialization failed'
        $content | Should -Match 'no-such-module'
    }
}

Describe 'Repair-WindowsPowerShellModulePath' {

    It 'drops PowerShell 7 module roots and keeps the Windows PowerShell ones first' {
        $saved = $env:PSModulePath
        try {
            $winPs = Join-Path $PSHOME 'Modules'
            $env:PSModulePath = 'C:\Users\x\Documents\PowerShell\Modules;C:\Program Files\PowerShell\Modules;c:\program files\windowsapps\microsoft.powershell_7.6.5.0_x64__8wekyb3d8bbwe\Modules;C:\Program Files\WindowsPowerShell\Modules;' + $winPs + ';C:\bin'
            if ($PSVersionTable.PSEdition -eq 'Core') {
                # A PowerShell 7 host keeps its own roots: the repair is a no-op there.
                $before = $env:PSModulePath
                Repair-WindowsPowerShellModulePath | Should -BeFalse
                $env:PSModulePath | Should -Be $before
                return
            }
            Repair-WindowsPowerShellModulePath | Should -BeTrue
            $roots = @($env:PSModulePath -split ';')
            $roots | Should -Not -Contain 'C:\Program Files\PowerShell\Modules'
            $roots | Should -Not -Contain 'C:\Users\x\Documents\PowerShell\Modules'
            ($roots | Where-Object { $_ -match 'microsoft\.powershell_' }) | Should -BeNullOrEmpty
            $roots | Should -Contain 'C:\Program Files\WindowsPowerShell\Modules'
            $roots | Should -Contain $winPs
            $roots | Should -Contain 'C:\bin'
        } finally {
            $env:PSModulePath = $saved
        }
    }

    It 'reports no change on a clean path and never drops WindowsPowerShell roots' {
        $saved = $env:PSModulePath
        try {
            $winPs = Join-Path $PSHOME 'Modules'
            $env:PSModulePath = 'C:\Program Files\WindowsPowerShell\Modules;' + $winPs
            Repair-WindowsPowerShellModulePath | Should -BeFalse
            $env:PSModulePath | Should -Be ('C:\Program Files\WindowsPowerShell\Modules;' + $winPs)
        } finally {
            $env:PSModulePath = $saved
        }
    }

    It 'drops the Modules folder of a portable PowerShell 7 that has a pwsh.exe beside it' {
        if ($PSVersionTable.PSEdition -eq 'Core') { Set-ItResult -Skipped -Because 'a PowerShell 7 host keeps its own roots'; return }
        $saved = $env:PSModulePath
        try {
            $portable = Join-Path $TestDrive 'pwsh7portable'
            [void](New-Item -ItemType Directory -Path (Join-Path $portable 'Modules') -Force)
            Set-Content -LiteralPath (Join-Path $portable 'pwsh.exe') -Value '' -Encoding Ascii
            $other = Join-Path $TestDrive 'ConsoleBin'
            [void](New-Item -ItemType Directory -Path $other -Force)
            $winPs = Join-Path $PSHOME 'Modules'
            $env:PSModulePath = (Join-Path $portable 'Modules') + ';' + $winPs + ';' + $other
            Repair-WindowsPowerShellModulePath | Should -BeTrue
            $roots = @($env:PSModulePath -split ';')
            $roots | Should -Not -Contain (Join-Path $portable 'Modules')
            $roots | Should -Contain $winPs
            $roots | Should -Contain $other
        } finally {
            $env:PSModulePath = $saved
        }
    }
}

Describe 'Stop-SuiteBgWork graveyard lifecycle' {

    It 'parks a stuck pipeline instead of blocking, then reaps it once stopped' {
        $rs = New-SuiteBgRunspace -ModulePath $script:manifest
        try {
            $ps = [powershell]::Create()
            $ps.Runspace = $rs
            [void]$ps.AddScript({ Start-Sleep -Seconds 60 })
            [void]$ps.BeginInvoke()
            Start-Sleep -Milliseconds 300

            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $yard = @(Stop-SuiteBgWork -PowerShell $ps -Graveyard @())
            $sw.Stop()
            $sw.ElapsedMilliseconds | Should -BeLessThan 2000 -Because 'BeginStop must not block on the sleeping pipeline'

            $deadline = (Get-Date).AddSeconds(15)
            while ($yard.Count -gt 0 -and (Get-Date) -lt $deadline) {
                Start-Sleep -Milliseconds 250
                $yard = @(Stop-SuiteBgWork -PowerShell $null -Graveyard $yard)
            }
            $yard.Count | Should -Be 0 -Because 'the stopped pipeline must eventually be reaped and disposed'
        } finally {
            Close-SuiteBgRunspace -Runspace $rs
            Complete-RunspaceClose -Runspace $rs
        }
    }

    It 'passes an empty teardown through untouched' {
        @(Stop-SuiteBgWork -PowerShell $null -Timer $null -Graveyard @()).Count | Should -Be 0
    }
}

Describe 'Close-SuiteBgRunspace' {

    It 'returns without blocking and tolerates null' {
        { Close-SuiteBgRunspace -Runspace $null } | Should -Not -Throw
        $rs = New-SuiteBgRunspace -ModulePath $script:manifest
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        { Close-SuiteBgRunspace -Runspace $rs } | Should -Not -Throw
        $sw.Stop()
        $sw.ElapsedMilliseconds | Should -BeLessThan 1500
        Complete-RunspaceClose -Runspace $rs
    }

    It 'has left the Opened state when it returns' {
        foreach ($i in 1..5) {
            $rs = New-SuiteBgRunspace -ModulePath $script:manifest
            Close-SuiteBgRunspace -Runspace $rs
            $state = [string]$rs.RunspaceStateInfo.State
            Complete-RunspaceClose -Runspace $rs
            $state | Should -Not -Be 'Opened' -Because 'a caller reuses a runspace that reports Opened'
        }
    }

    # A stop cannot interrupt Thread.Sleep, so a Close on the thread of the caller returns only when the sleep ends.
    It 'does not run Close on the thread of the caller' {
        $rs = New-SuiteBgRunspace -ModulePath $script:manifest
        $ps = [powershell]::Create()
        try {
            $ps.Runspace = $rs
            $started = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
            [void]$ps.AddScript({ param($flag) [void]$flag.Add(1); [System.Threading.Thread]::Sleep(5000) }).AddArgument($started)
            $async = $ps.BeginInvoke()
            $until = (Get-Date).AddSeconds(10)
            while ($started.Count -eq 0 -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 20 }
            $started.Count | Should -Be 1

            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            Close-SuiteBgRunspace -Runspace $rs
            $sw.Stop()

            $sw.ElapsedMilliseconds | Should -BeLessThan 2500 -Because 'the pipeline sleeps for 5 seconds'
            $async.IsCompleted | Should -BeFalse -Because 'the function must return while the pipeline still runs'
            $rs.RunspaceStateInfo.State | Should -Not -Be 'Opened'
        }
        finally {
            Complete-RunspaceClose -Runspace $rs -TimeoutSec 20
            $ps.Dispose()
        }
    }

    # A real host process of the same edition: only the end of a process shows that no thread of the runspace is left.
    It 'lets the process end after the close of a runspace that is <State>' -ForEach @(@{ State = 'idle' }, @{ State = 'busy' }) {
        $child = @'
Import-Module -Name '{0}' -Force -DisableNameChecking
$rs = New-SuiteBgRunspace -ModulePath '{0}'
if ('{1}' -eq 'busy') {{
    $flag = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript('param($f) [void]$f.Add(1); Start-Sleep -Seconds 60').AddArgument($flag).BeginInvoke()
    $ready = (Get-Date).AddSeconds(10)
    while ($flag.Count -eq 0 -and (Get-Date) -lt $ready) {{ Start-Sleep -Milliseconds 20 }}
    if ($flag.Count -eq 0) {{ exit 4 }}
}}
Close-SuiteBgRunspace -Runspace $rs
$until = (Get-Date).AddSeconds(20)
while ($rs.RunspaceStateInfo.State -ne 'Closed' -and (Get-Date) -lt $until) {{ Start-Sleep -Milliseconds 100 }}
exit $(if ($rs.RunspaceStateInfo.State -eq 'Closed') {{ 0 }} else {{ 3 }})
'@ -f $script:manifest.Replace("'", "''"), $State
        $start = New-Object System.Diagnostics.ProcessStartInfo
        $start.FileName = (Get-Process -Id $PID).Path
        $start.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($child))
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $process = [System.Diagnostics.Process]::Start($start)
        try {
            $process.WaitForExit(60000) | Should -BeTrue -Because 'a thread of a closed runspace must not hold the process'
            $process.ExitCode | Should -Be 0
        }
        finally {
            if (-not $process.HasExited) { $process.Kill() }
            $process.Dispose()
        }
    }
}
