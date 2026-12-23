#Requires -Modules Pester

<#
.SYNOPSIS
    Tests for the hygiene of the GitHub workflows of the suite: no expression inside a script, the clones of the release are
    checked against the commit of their tag, Pester comes from a package with a pinned hash, and the signer pin of the release
    equals the pin of the update check.
#>

BeforeDiscovery {
    $script:WorkflowDir = Join-Path (Split-Path $PSScriptRoot -Parent) '.github\workflows'
    $script:WorkflowFiles = @(Get-ChildItem -LiteralPath $script:WorkflowDir -Filter '*.yml' | ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } })
}

BeforeAll {
    $script:Root = Split-Path $PSScriptRoot -Parent
    $script:WorkflowDir = Join-Path $script:Root '.github\workflows'

    # The text of every run: block of a workflow, with the line number of its first line.
    function Get-RunBlock {
        param([string]$Path)
        $lines = @(Get-Content -LiteralPath $Path)
        $blocks = @()
        $i = 0
        while ($i -lt $lines.Count) {
            if ($lines[$i] -match '^(\s*)(-\s+)?run:\s*(.*)$') {
                $indent = $Matches[1].Length + $(if ($Matches[2]) { $Matches[2].Length } else { 0 })
                $first = $Matches[3]
                $start = $i + 1
                $body = New-Object System.Collections.Generic.List[string]
                if ($first -match '^[|>][-+]?\s*$') {
                    $j = $i + 1
                    while ($j -lt $lines.Count -and ($lines[$j].Trim().Length -eq 0 -or ($lines[$j].Length - $lines[$j].TrimStart().Length) -gt $indent)) { $body.Add($lines[$j]); $j++ }
                    $i = $j - 1
                }
                else { $body.Add($first) }
                $blocks += [pscustomobject]@{ Line = $start; Text = ($body -join "`n") }
            }
            $i++
        }
        return $blocks
    }
}

Describe 'Workflow <Name>' -ForEach $script:WorkflowFiles {
    It 'has no ${{ }} expression inside a run: script' {
        $found = @(Get-RunBlock -Path $Path | Where-Object { $_.Text -match '\$\{\{' } | ForEach-Object { 'line ' + $_.Line })
        $found | Should -BeNullOrEmpty -Because 'a value belongs in env: and the script reads it from the environment'
    }

    It 'does not install a module from the repository with Install-Module' {
        (Get-Content -LiteralPath $Path -Raw) | Should -Not -Match 'Install-Module'
    }
}

Describe 'The Pester install of the workflows' {
    It 'uses the package script with the hash check in all four test jobs' {
        $count = 0
        foreach ($name in 'ci.yml', 'release.yml') {
            $text = Get-Content -LiteralPath (Join-Path $script:WorkflowDir $name) -Raw
            $count += ([regex]::Matches($text, [regex]::Escape('& ./tools/Install-PinnedPester.ps1'))).Count
        }
        $count | Should -Be 4
    }
}

Describe 'The clones of the release build' {
    It 'check the commit of each clone against the commit that the tag names' {
        $text = Get-Content -LiteralPath (Join-Path $script:WorkflowDir 'release.yml') -Raw
        $text | Should -Match 'repos/jasonulbright/\$repo/commits/\$tag'
        $text | Should -Match 'rev-parse HEAD'
        $text | Should -Match 'if \(\$head -ne \$expected\) \{ throw'
    }
}

Describe 'The signer pin of the release' {
    It 'equals the pin of the update check' {
        $module = Get-Content -LiteralPath (Join-Path $script:Root 'SuiteCommon\SuiteCommon.psm1') -Raw
        $m = [regex]::Match($module, '\$script:SuiteUpdateIssuerPins\s*=\s*@\(([^)]*)\)')
        $m.Success | Should -BeTrue
        $inModule = @([regex]::Matches($m.Groups[1].Value, "'([0-9A-F]{64})'") | ForEach-Object { $_.Groups[1].Value })
        $release = Get-Content -LiteralPath (Join-Path $script:WorkflowDir 'release.yml') -Raw
        $r = [regex]::Match($release, '\$pins\s*=\s*@\(([^)]*)\)')
        $r.Success | Should -BeTrue
        $inRelease = @([regex]::Matches($r.Groups[1].Value, "'([0-9A-F]{64})'") | ForEach-Object { $_.Groups[1].Value })
        $inModule.Count | Should -BeGreaterThan 0
        $inRelease | Should -Be $inModule
    }

    It 'is checked in the step that verifies the signature' {
        $release = Get-Content -LiteralPath (Join-Path $script:WorkflowDir 'release.yml') -Raw
        $release | Should -Match 'not issued by a pinned authority'
    }
}

Describe 'Install-PinnedPester.ps1' {
    BeforeAll {
        $script:Script = Join-Path $script:Root 'tools\Install-PinnedPester.ps1'
        $stage = Join-Path $TestDrive 'stage'
        [void](New-Item -ItemType Directory -Path $stage -Force)
        Set-Content -LiteralPath (Join-Path $stage 'Pester.psd1') -Value "@{ ModuleVersion = '5.7.1' }" -Encoding ASCII
        $script:Package = Join-Path $TestDrive 'package.nupkg'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [System.IO.Compression.ZipFile]::CreateFromDirectory($stage, $script:Package)
        $sha = [System.Security.Cryptography.SHA512]::Create()
        try { $script:GoodHash = [Convert]::ToBase64String($sha.ComputeHash([System.IO.File]::ReadAllBytes($script:Package))) }
        finally { $sha.Dispose() }
    }

    It 'unpacks a package whose SHA-512 is the pinned one' {
        $root = Join-Path $TestDrive 'modules-good'
        & $script:Script -PackagePath $script:Package -Sha512 $script:GoodHash -ModuleRoot $root | Out-Null
        Test-Path -LiteralPath (Join-Path $root 'Pester\5.7.1\Pester.psd1') | Should -BeTrue
    }

    It 'installs nothing from a package with another SHA-512' {
        $root = Join-Path $TestDrive 'modules-bad'
        $other = [Convert]::ToBase64String((New-Object byte[] 64))
        { & $script:Script -PackagePath $script:Package -Sha512 $other -ModuleRoot $root } | Should -Throw '*Nothing was installed*'
        Test-Path -LiteralPath (Join-Path $root 'Pester') | Should -BeFalse
    }

    It 'refuses a package over the size limit' {
        $root = Join-Path $TestDrive 'modules-big'
        { & $script:Script -PackagePath $script:Package -Sha512 $script:GoodHash -MaxBytes 10 -ModuleRoot $root } | Should -Throw '*size limit*'
        Test-Path -LiteralPath (Join-Path $root 'Pester') | Should -BeFalse
    }

    It 'has the pinned SHA-512 of Pester 5.7.1 as its default' {
        (Get-Content -LiteralPath $script:Script -Raw) | Should -Match ([regex]::Escape('TZlqSN2UgW0mtOnmk1ro5sy8Gfg5DqOCY0XxIeHOKufM4WNptRfBkM6tBev/AxI/gmarvTVWBK3V8SnCTc8oAg=='))
    }
}
