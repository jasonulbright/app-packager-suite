#Requires -Modules Pester

<#
.SYNOPSIS
    Guard for decision D-103: the launcher, the shared library and the installer write buttons, window
    titles, dialog titles, check boxes, field labels and tool names in Title Case. Body text, messages
    and tooltips stay in sentence case.

.DESCRIPTION
    The tests read the source text and its AST. They create no window. The last group proves that the
    saved launcher settings still load: no stored value is a label, so a label change cannot orphan them.
#>

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:LauncherPath = Join-Path $script:RepoRoot 'start-suite.ps1'
    $script:LibraryPath = Join-Path $script:RepoRoot 'SuiteCommon\SuiteCommon.psm1'
    $script:InstallerPath = Join-Path $script:RepoRoot 'installer\suite.nsi'

    # The same rule as Test-TitleCase of the tool repositories (Tests\ThemeGuardHelpers.ps1).
    function Test-TitleCase {
        param([string]$Text)
        $clean = ($Text -replace '\.\.\.$', '').Trim()
        if ([string]::IsNullOrWhiteSpace($clean)) { return $true }
        $small = @('a', 'an', 'the', 'and', 'or', 'of', 'to', 'in', 'on', 'for', 'per', 'by', 'at', 'as', 'but', 'nor', 'with', 'from')
        $words = @($clean -split '\s+')
        for ($i = 0; $i -lt $words.Count; $i++) {
            $word = $words[$i].Trim(',', ':', '(', ')')
            if (-not $word -or $word -notmatch '[A-Za-z]') { continue }
            $edge = ($i -eq 0 -or $i -eq $words.Count - 1)
            if (-not $edge -and ($small -contains $word)) { continue }
            if ($word -cnotmatch '^[A-Z0-9#<\[\(\{]') { return $false }
        }
        return $true
    }

    function Get-XamlLabel {
        # The Content, Header and Title attributes of every XAML block of a script, and the Text of a TextBlock that is a
        # label (no final period). A binding and an empty value are left out.
        param([string]$Text)
        $out = New-Object System.Collections.Generic.List[string]
        foreach ($m in [regex]::Matches($Text, '(?s)<Controls:MetroWindow\b.*?</Controls:MetroWindow>')) {
            foreach ($a in [regex]::Matches($m.Value, '\b(Content|Header|Title)="([^"{][^"]*)"')) { $out.Add($a.Groups[2].Value) }
            foreach ($t in [regex]::Matches($m.Value, '<TextBlock\b[^>]*?\bText="([^"{][^"]*)"')) {
                if ($t.Groups[1].Value -notmatch '\.$') { $out.Add($t.Groups[1].Value) }
            }
        }
        , @($out)
    }

    function Get-TitleArgument {
        # The string literal after -Title in a command of a script, and the default value of a Title parameter.
        param([string]$Path)
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        $out = New-Object System.Collections.Generic.List[string]
        foreach ($c in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
            $els = $c.CommandElements
            for ($i = 0; $i -lt $els.Count - 1; $i++) {
                if ($els[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and $els[$i].ParameterName -eq 'Title' -and
                    $els[$i + 1] -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $out.Add($els[$i + 1].Value) }
            }
        }
        foreach ($p in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.ParameterAst] -and $n.Name.VariablePath.UserPath -eq 'Title' }, $true)) {
            if ($p.DefaultValue -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $out.Add($p.DefaultValue.Value) }
        }
        , @($out)
    }
}

Describe 'Title Case of the launcher' {
    It 'recognises the Title Case rule' {
        Test-TitleCase 'Check for Updates' | Should -BeTrue
        Test-TitleCase 'Check for updates' | Should -BeFalse
        Test-TitleCase 'Connection Profile Not Saved' | Should -BeTrue
        Test-TitleCase 'Update failed' | Should -BeFalse
    }

    It 'has Title Case in every button, window title and label of the launcher window' {
        $labels = Get-XamlLabel -Text ([IO.File]::ReadAllText($script:LauncherPath))
        $labels.Count | Should -BeGreaterThan 5
        $labels | Should -Contain 'Release Notes'
        $labels | Should -Contain 'Check for Updates'
        @($labels | Where-Object { -not (Test-TitleCase $_) }) | Should -BeNullOrEmpty
    }

    It 'has Title Case in the title of every message box and confirmation of the launcher' {
        $titles = Get-TitleArgument -Path $script:LauncherPath
        $titles.Count | Should -BeGreaterOrEqual 4
        @($titles | Where-Object { -not (Test-TitleCase $_) }) | Should -BeNullOrEmpty
    }

    It 'has Title Case in every tool name of the tile registry and in the theme labels' {
        $text = [IO.File]::ReadAllText($script:LauncherPath)
        $names = @([regex]::Matches($text, "Folder\s*=\s*'[^']+';\s*Name\s*=\s*'([^']+)'") | ForEach-Object { $_.Groups[1].Value })
        $names.Count | Should -Be 13
        $themes = @([regex]::Matches($text, "\.Text = '((?:Dark|Light) Theme)'") | ForEach-Object { $_.Groups[1].Value })
        $themes.Count | Should -BeGreaterOrEqual 2
        @(($names + $themes) | Where-Object { -not (Test-TitleCase $_) }) | Should -BeNullOrEmpty
    }
}

Describe 'Title Case of the shared dialogs' {
    It 'has Title Case in every button, header and title of the dialog XAML of SuiteCommon' {
        $labels = Get-XamlLabel -Text ([IO.File]::ReadAllText($script:LibraryPath))
        $labels.Count | Should -BeGreaterThan 5
        @($labels | Where-Object { -not (Test-TitleCase $_) }) | Should -BeNullOrEmpty
    }

    It 'has Title Case in every default dialog title of SuiteCommon' {
        $titles = Get-TitleArgument -Path $script:LibraryPath
        $titles | Should -Contain 'Working'
        $titles | Should -Contain 'Pick Collection'
        @($titles | Where-Object { -not (Test-TitleCase $_) }) | Should -BeNullOrEmpty
    }

    It 'has Title Case in the accessibility name of the footer site text' {
        [IO.File]::ReadAllText($script:LibraryPath) | Should -Match "SetName\(\`$site, 'Site Connection'\)"
    }
}

Describe 'Title Case of the installer pages' {
    It 'has Title Case in the page header and the check boxes of the uninstaller' {
        $text = [IO.File]::ReadAllText($script:InstallerPath)
        $headers = @([regex]::Matches($text, '(?m)^\s*!insertmacro MUI_HEADER_TEXT "([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
        $boxes = @([regex]::Matches($text, '(?m)^\s*\$\{NSD_CreateCheckbox\}\s+\S+\s+\S+\s+\S+\s+\S+\s+"([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
        $headers.Count | Should -BeGreaterOrEqual 1
        $boxes.Count | Should -BeGreaterOrEqual 1
        @(($headers + $boxes) | Where-Object { -not (Test-TitleCase $_) }) | Should -BeNullOrEmpty
    }
}

Describe 'Saved launcher settings after the label change' {
    BeforeAll {
        Get-Module SuiteCommon | Remove-Module -Force -ErrorAction SilentlyContinue
        Import-Module (Join-Path $script:RepoRoot 'SuiteCommon\SuiteCommon.psd1') -Force -DisableNameChecking -WarningAction SilentlyContinue
    }
    AfterAll {
        Get-Module SuiteCommon | Remove-Module -Force -ErrorAction SilentlyContinue
    }

    It 'loads a settings file that an earlier version wrote, with every value unchanged' {
        $path = Join-Path $TestDrive 'suite.settings.json'
        $old = '{ "SiteCode": "ABC", "SMSProvider": "cm01.example.test", "DarkMode": false, "ToolsRoot": "C:\\Tools" }'
        Set-Content -LiteralPath $path -Value $old -Encoding ASCII
        $prefs = Read-SuiteSettings -Path $path -Defaults @{ SiteCode = ''; SMSProvider = ''; DarkMode = $true; ToolsRoot = '' }
        $prefs['SiteCode'] | Should -Be 'ABC'
        $prefs['SMSProvider'] | Should -Be 'cm01.example.test'
        $prefs['DarkMode'] | Should -BeFalse
        $prefs['ToolsRoot'] | Should -Be 'C:\Tools'
    }

    It 'stores no label text in the settings file: the keys are fixed names and the theme is a flag' {
        $text = [IO.File]::ReadAllText($script:LauncherPath)
        $m = [regex]::Match($text, '(?s)Read-SuiteSettings -Path \$script:SettingsPath -Defaults @\{(.*?)\}')
        $m.Success | Should -BeTrue
        $keys = @([regex]::Matches($m.Groups[1].Value, '(?m)^\s*(\w+)\s*=') | ForEach-Object { $_.Groups[1].Value })
        $keys | Should -Be @('SiteCode', 'SMSProvider', 'DarkMode', 'ToolsRoot')
    }
}
