<#
.SYNOPSIS
    Copies a repo folder to a lab computer and runs one command there over WinRM, for lint and tests that open no window.

.DESCRIPTION
    Runs on CM01 by default. The command runs in Windows PowerShell 5.1 in session 0, where no window shows,
    so window tests stay skipped (SUITE_ALLOW_WINDOW_TESTS is not set). Run a window test with
    tools\Run-VisibleProbe.ps1 instead: it shows the windows in the labadmin session of CLIENT01.
    The copy is removed when the command ends.

.PARAMETER Worktree
    The repo folder to copy (the .git folder is left out).
.PARAMETER ProbeArgs
    The command text, for example: Import-Module Pester -MinimumVersion 5.0; Invoke-Pester -Path .\Tests -Output Minimal
.PARAMETER Target
    The lab computer. Default CM01.
.PARAMETER Minutes
    The time limit of the run. A run that is not finished by then is ended and reported as a failure. Default 20.
.PARAMETER WithRepos
    Clone the 11 component repositories into a folder next to the copy and set SUITE_REPOS_ROOT and SUITE_REQUIRE_REPOS=1, as the
    CI workflow does, so the repository x guard matrix (Tests\RepoGuardMatrix.Tests.ps1) runs and does not skip. Needs git and
    internet access on the lab computer. The clones are removed when the command ends.
.PARAMETER OutFile
    A file that receives the output. Without it the output goes to the pipeline.
.PARAMETER CredentialScript
    A script outside the repo that sets $LabCredential (a PSCredential). The script is never printed.
#>
param(
    [Parameter(Mandatory)][string]$Worktree,
    [Parameter(Mandatory)][string]$ProbeArgs,
    [string]$Target = 'CM01',
    [switch]$WithRepos,
    [string]$OutFile,
    [int]$Minutes = 20,
    [string]$CredentialScript = 'C:\projects\app-packager\docs\lab-credentials.local.ps1'
)
$ErrorActionPreference = 'Stop'
. $CredentialScript
$dest = 'C:\Temp\fc-' + (Split-Path $Worktree -Leaf)
$repoDest = $dest + '.repos'
$repos = 'client-health', 'collection-and-compliance-manager', 'collection-manager', 'deployment-helper', 'detection-tester', 'device-inspector', 'dp-content-manager', 'installer-analysis', 'maintenance-window-manager', 'pivots-and-scripts', 'site-hygiene', 'update-planner'
# The command runs in a job object on the lab computer (tools\ProcessJob.ps1). The job ends what the command started and nothing else:
# at the end of the run, at the time limit, and when the remote session ends. No process is found through a parent id, a name or a
# command line.
$jobText = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'ProcessJob.ps1') -Raw
$s = New-PSSession -ComputerName $Target -Credential $LabCredential
try {
    Invoke-Command $s { param($d) Set-Location C:\; if (Test-Path $d) { Remove-Item $d -Recurse -Force }; New-Item -ItemType Directory $d -Force | Out-Null } -ArgumentList $dest
    foreach ($i in Get-ChildItem -LiteralPath $Worktree -Force | Where-Object { $_.Name -ne '.git' }) { Copy-Item -LiteralPath $i.FullName -Destination "$dest\$($i.Name)" -ToSession $s -Recurse -Force }
    # -NonInteractive: a missing mandatory parameter fails the test instead of waiting for input.
    $job = Invoke-Command $s {
        param($lib, $d, $a, $m, $withRepos, $repoRoot, $repoNames)
        . ([scriptblock]::Create($lib))
        Set-Location $d
        if ($withRepos) {
            if (Test-Path $repoRoot) { Remove-Item $repoRoot -Recurse -Force }
            New-Item -ItemType Directory $repoRoot -Force | Out-Null
            foreach ($repo in $repoNames) {
                git clone --quiet --depth 1 "https://github.com/jasonulbright/$repo.git" (Join-Path $repoRoot $repo)
                if ($LASTEXITCODE -ne 0) { throw "clone failed for $repo" }
            }
            $env:SUITE_REPOS_ROOT = $repoRoot
            $env:SUITE_REQUIRE_REPOS = '1'
        }
        # The log is next to the copy, not in it: a test that reads every file of the copy must not meet a file that is being written.
        $log = $d + '.run.log'
        try { Invoke-JobCommand -Command $a -LogFile $log -Minutes $m } finally { Set-Location C:\; Remove-Item -LiteralPath $log -Force -ErrorAction SilentlyContinue }
    } -ArgumentList $jobText, $dest, $ProbeArgs, $Minutes, $WithRepos.IsPresent, $repoDest, $repos -AsJob
    # The lab computer ends the run at the limit. The extra minutes cover a lab computer that does not answer: stopping the remote
    # pipeline then runs the finally block that closes the job.
    if (Wait-Job $job -Timeout (($Minutes + 3) * 60)) {
        $out = Receive-Job $job
    }
    else {
        Stop-Job $job
        $out = "FAIL: the run did not answer in $($Minutes + 3) minutes and was ended.`nEXIT=1"
    }
    Remove-Job $job -Force
    if ($OutFile) { $out | Set-Content -LiteralPath $OutFile -Encoding Ascii } else { $out }
}
finally {
    try { Invoke-Command $s { param($d, $r) Set-Location C:\; Remove-Item $d, $r -Recurse -Force -ErrorAction SilentlyContinue } -ArgumentList $dest, $repoDest } catch { $null = $_ }
    Remove-PSSession $s
}
