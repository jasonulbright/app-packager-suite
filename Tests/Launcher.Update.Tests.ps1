#Requires -Modules Pester

<#
.SYNOPSIS
    Tests that the launcher downloads an update off the UI thread behind a dialog with Cancel, and that it starts Windows
    PowerShell from the system folder.

.DESCRIPTION
    start-suite.ps1 is a window script, so the tests read its syntax tree and do not run it.
#>

BeforeAll {
    $script:LauncherPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'start-suite.ps1'
    $errors = $null
    $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:LauncherPath, [ref]$null, [ref]$errors)
    if (@($errors).Count -gt 0) { throw 'start-suite.ps1 does not parse.' }

    $handlers = $script:Ast.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
            $n.Member.Value -eq 'Add_Click' -and $n.Expression.Extent.Text -eq '$btnUpdateNow'
        }, $true)
    $script:Handler = @($handlers)[0]
    $script:HandlerBlock = $script:Handler.Arguments[0]
}

Describe 'The update button of the launcher' {
    It 'has a click handler' {
        $script:Handler | Should -Not -BeNullOrEmpty
    }

    It 'calls Get-SuiteUpdateDownload only inside the script block of Invoke-SuiteUiWork' {
        $calls = @($script:HandlerBlock.FindAll({
                    param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Get-SuiteUpdateDownload'
                }, $true))
        $calls.Count | Should -Be 1
        $work = @($script:HandlerBlock.FindAll({
                    param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-SuiteUiWork'
                }, $true))
        $work.Count | Should -Be 1
        $blocks = @($work[0].FindAll({ param($n) $n -is [System.Management.Automation.Language.ScriptBlockExpressionAst] }, $true))
        $inside = $false
        foreach ($b in $blocks) {
            if ($calls[0].Extent.StartOffset -ge $b.Extent.StartOffset -and $calls[0].Extent.EndOffset -le $b.Extent.EndOffset) { $inside = $true }
        }
        $inside | Should -BeTrue
    }

    It 'passes the cancel state of the work to the download' {
        $call = @($script:HandlerBlock.FindAll({
                    param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Get-SuiteUpdateDownload'
                }, $true))[0]
        $call.Extent.Text | Should -Match '-CancelState \$State'
    }

    It 'makes the work cancellable: read-only, so that Cancel closes the dialog at once' {
        $work = @($script:HandlerBlock.FindAll({
                    param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-SuiteUiWork'
                }, $true))[0]
        $names = @($work.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName })
        $names | Should -Contain 'ReadOnly'
    }

    It 'starts the installer only after the work returned a result, and closes the window after that' {
        $text = $script:HandlerBlock.Extent.Text
        $iWork = $text.IndexOf('Invoke-SuiteUiWork')
        $iStart = $text.IndexOf('Start-SuiteUpdateInstaller')
        $iClose = $text.IndexOf('$window.Close()')
        $iWork | Should -BeGreaterThan 0
        $iStart | Should -BeGreaterThan $iWork
        $iClose | Should -BeGreaterThan $iStart
        $text | Should -Match 'CancelRequested'
        $text | Should -Match 'Nothing was installed'
    }

    It 'uses a runspace that it closes when the handler ends' {
        $text = $script:HandlerBlock.Extent.Text
        $text | Should -Match 'New-SuiteBgRunspace'
        $text | Should -Match '\$updateRunspace\.Close\(\)'
    }
}

Describe 'The Windows PowerShell that the launcher starts' {
    It 'is never started by its bare name' {
        $starts = @($script:Ast.FindAll({
                    param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Start-Process'
                }, $true))
        $starts.Count | Should -BeGreaterThan 0
        foreach ($c in $starts) {
            $c.Extent.Text | Should -Not -Match "Start-Process\s+(-FilePath\s+)?['""]?powershell(\.exe)?['""]?\s"
        }
    }

    It 'takes powershell.exe from the system folder at both starts' {
        $text = Get-Content -LiteralPath $script:LauncherPath -Raw
        ([regex]::Matches($text, [regex]::Escape("System32\WindowsPowerShell\v1.0\powershell.exe"))).Count | Should -BeGreaterOrEqual 2
    }

    It 'quotes the script path as ConvertTo-SuiteNativeArgument does, for every path that Windows allows' {
        Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'SuiteCommon\SuiteCommon.psd1') -Force -DisableNameChecking -WarningAction SilentlyContinue
        try {
            foreach ($path in 'C:\Tools\start-suite.ps1', 'C:\Program Files\AppPackager Suite\start-suite.ps1', "C:\Jason's Tools\start-suite.ps1", 'D:\a & b\start-suite.ps1') {
                $inline = "`"$path`""
                $inline | Should -Be (ConvertTo-SuiteNativeArgument -Value $path)
            }
        }
        finally { Get-Module SuiteCommon | Remove-Module -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'The release notes button of the launcher' {
    It 'opens only an address of the suite repository' {
        (Get-Content -LiteralPath $script:LauncherPath -Raw) | Should -Match ([regex]::Escape("-match '^https://github\.com/jasonulbright/app-packager-suite/'"))
    }
}
