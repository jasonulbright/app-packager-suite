#Requires -Modules Pester

<#
.SYNOPSIS
    Pester 5.x guard: every PowerShell source file and every file a script or test reads is plain ASCII
    (.ps1 .psm1 .psd1 .ps1xml .json .xml .xaml .csv .txt .config .md).
    No UTF-8 BOM, no byte above 0x7F (no em dash, en dash, emoji, curly quote or accented letter).
    Output a non-ASCII character with a code, for example [char]0x00B7 or [char]::ConvertFromUtf32(0x1F642).
    PowerShell 5.1 reads a file without a BOM as ANSI, so a non-ASCII character in a script changes or breaks it.
    Third-party files under Lib (except Lib\SuiteCommon), .git, .claude, node_modules and TestResults are not checked.
#>

BeforeDiscovery {
    . "$PSScriptRoot\SourceFiles.ps1"
    $script:Root = Split-Path -Path $PSScriptRoot -Parent
    $script:Files = @(Get-ChildItem -LiteralPath $script:Root -Recurse -File | Select-SourceFile -Root $script:Root |
            Where-Object { $_.Extension -in '.ps1', '.psm1', '.psd1', '.ps1xml', '.json', '.xml', '.xaml', '.csv', '.txt', '.config', '.md' } |
            Where-Object { $_.FullName.Substring($script:Root.Length) -notmatch '^[\\/]Lib[\\/](?!SuiteCommon)|[\\/](\.git|\.claude|node_modules|TestResults)[\\/]' } |
            ForEach-Object { @{ Path = $_.FullName; Name = $_.FullName.Substring($script:Root.Length + 1) } })
}

BeforeAll {
    . "$PSScriptRoot\SourceFiles.ps1"
}

Describe 'PowerShell source and data files are plain ASCII' {
    It 'checks at least one PowerShell file' {
        # BeforeDiscovery variables are not visible in the run phase: look again.
        $root = Split-Path -Path $PSScriptRoot -Parent
        @(Get-ChildItem -LiteralPath $root -Recurse -File | Select-SourceFile -Root $root | Where-Object { $_.Extension -in '.ps1', '.psm1', '.psd1' }).Count | Should -BeGreaterThan 0
    }

    It 'does not read run output' {
        . "$PSScriptRoot\SourceFiles.ps1"
        $temp = Join-Path ([IO.Path]::GetTempPath()) ('sourcefiles-' + [guid]::NewGuid().ToString('N'))
        try {
            foreach ($relative in 'Logs\a.txt', 'Reports\a.csv', 'TestResults\a.xml', 'a.probe.local.json', 'a.prefs.json', 'a.windowstate.json', 'suite.settings.json', 'Module\kept.ps1', 'Module\Logs.ps1') {
                $file = Join-Path $temp $relative
                [void](New-Item -ItemType Directory -Path (Split-Path $file -Parent) -Force)
                [IO.File]::WriteAllText($file, 'x')
            }
            $seen = @(Get-ChildItem -LiteralPath $temp -Recurse -File | Select-SourceFile -Root $temp | ForEach-Object { $_.Name } | Sort-Object)
            ($seen -join ',') | Should -Be 'kept.ps1,Logs.ps1'
        }
        finally { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'has no BOM and no non-ASCII byte in <Name>' -ForEach $script:Files {
        $bytes = [IO.File]::ReadAllBytes($Path)
        $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
        $hasBom | Should -BeFalse -Because 'a UTF-8 BOM is not allowed; remove it'
        # Fast check first (one pass in .NET); the line numbers are found only for a file that fails.
        $isAscii = -not [regex]::IsMatch([Text.Encoding]::GetEncoding(28591).GetString($bytes), '[^\x00-\x7F]')
        $bad = New-Object System.Collections.Generic.List[string]
        if (-not $isAscii) {
            $line = 1
            for ($i = 0; $i -lt $bytes.Length; $i++) {
                if ($bytes[$i] -eq 10) { $line++ }
                elseif ($bytes[$i] -gt 127) { $bad.Add(('line {0}' -f $line)); while ($i + 1 -lt $bytes.Length -and $bytes[$i + 1] -gt 127) { $i++ } }
            }
        }
        $bad | Select-Object -First 5 | Should -BeNullOrEmpty -Because 'use [char] codes for non-ASCII characters'
    }
}
