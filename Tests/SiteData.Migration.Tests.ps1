#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.1.0' }

<#
.SYNOPSIS
    Hash harness of the single-site migration (Q-112c), PowerShell side: Invoke-SuiteSiteMigration.

.DESCRIPTION
    Each test seeds an old-layout profile in a temp folder: launcher settings, PowerShell app preferences with secrets,
    history, Check ConfigMgr results, tool preferences, reports, rings, rollouts, audit logs, Pivots sessions, user
    templates. It runs the migration and compares the SHA-256 of every old file before and after. Site codes are
    fictional (AB1, CD2) and hosts are example.com. Nothing touches the real profile or the real data root.
    Run: Invoke-Pester -Path .\Tests\SiteData.Migration.Tests.ps1 -Output Detailed
#>

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\SuiteCommon\SuiteCommon.psd1') -Force -DisableNameChecking
    $script:Manifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Fixtures\SiteData\scope-manifest.json') -Raw | ConvertFrom-Json
    $script:Fixed = [datetime]::new(2026, 11, 22, 8, 0, 0, [DateTimeKind]::Utc)
    $script:Secrets = @('ghp_FAKE_github_token_1234', 'FAKE_intune_secret_value', 'FAKE_teamviewer_api_token', 'FAKE_nvd_key_value', 'https://hooks.example.com/FAKE_webhook')

    function Write-Seed {
        param([string]$Root, [string]$Relative, [string]$Text)
        $p = Join-Path $Root $Relative
        $d = Split-Path $p -Parent
        if (-not (Test-Path $d)) { [void](New-Item -ItemType Directory -Path $d -Force) }
        [IO.File]::WriteAllText($p, $Text, (New-Object Text.UTF8Encoding($false)))
    }

    function New-LegacyProfile {
        param([string]$Temp, [string]$SiteCode = 'AB1', [switch]$NoCode)
        $suite = Join-Path $Temp 'AppPackagerSuite'
        $local = Join-Path $Temp 'Local'
        $launcher = @{ SiteCode = $(if ($NoCode) { '' } else { $SiteCode }); SMSProvider = 'cm01.example.com'; DarkMode = $true; ToolsRoot = '' }
        Write-Seed $suite 'app-packager-suite\suite.settings.json' ($launcher | ConvertTo-Json)
        Write-Seed $suite 'app-packager-suite\suite.windowstate.json' '{"Left":10}'
        $prefs = [ordered]@{
            SiteCode = $(if ($NoCode) { '' } else { $SiteCode }); ProviderMachineName = 'cm01.example.com'; FileShareRoot = '\\files.example.com\content$'
            ContentDistribution = @{ DistributionPointGroup = 'All DPs'; TestCollection = 'Test Devices' }
            Wsus = @{ Server = 'wsus01.example.com'; Port = 8530 }; Theme = 'Dark'
            GitHubToken = $script:Secrets[0]; Intune = @{ TenantId = 'tenant.example.com'; ClientSecret = $script:Secrets[1] }
        }
        Write-Seed $suite 'app-packager\AppPackager.preferences.json' ($prefs | ConvertTo-Json -Depth 6)
        Write-Seed $suite 'app-packager\Packagers\packager-preferences.json' '{"opt":1}'
        Write-Seed $suite 'app-packager\Packagers\teamviewer-host-config.json' ('{"ApiToken":"' + $script:Secrets[2] + '"}')
        Write-Seed $suite 'app-packager\VersionMonitor\monitor-config.json' ('{"MECM":{"SiteCode":"' + $SiteCode + '","ServerFQDN":"cm01.example.com"},"NvdApiKey":"' + $script:Secrets[3] + '","WebhookUrl":"' + $script:Secrets[4] + '"}')
        Write-Seed $suite 'app-packager\Logs\app.log' 'log line'
        Write-Seed $suite 'site-hygiene\SiteHygiene.prefs.json' ('{"DarkMode":true,"SMSProvider":"cm01.example.com","SiteCode":"' + $SiteCode + '","SQLServer":"sql01.example.com"}')
        Write-Seed $suite 'site-hygiene\lastscan.json' '{"scanned":"2026-11-20"}'
        Write-Seed $suite 'site-hygiene\suppressions.json' '{"suppressed":["OBJ-1"]}'
        Write-Seed $suite 'site-hygiene\History\metrics-history.csv' "date,count`n2026-11-20,3`n"
        Write-Seed $suite 'site-hygiene\Reports\hygiene-1.html' '<html>r</html>'
        Write-Seed $suite 'deployment-helper\DeploymentHelper.prefs.json' ('{"SMSProvider":"cm01.example.com","SiteCode":"' + $SiteCode + '","DeploymentAuditLogPath":"C:\\old\\audit.jsonl"}')
        Write-Seed $suite 'deployment-helper\Rings\plan-1.json' '{"name":"Pilot","collection":"Pilot Devices"}'
        Write-Seed $suite 'deployment-helper\Rings\runs\run-001.json' '{"run":1}'
        Write-Seed $suite 'deployment-helper\Rollouts\roll-1.json' '{"roll":1}'
        Write-Seed $suite 'deployment-helper\Logs\deployment-audit.jsonl' "{`"op`":`"deploy`"}`n"
        Write-Seed $suite 'deployment-helper\Templates\mine.json' '{"user":"template"}'
        Write-Seed $suite 'update-planner\UpdatePlanner.prefs.json' ('{"SiteCode":"' + $SiteCode + '","SMSProvider":"cm01.example.com","Waves":["COL00001|Wave 1"],"Spacing":7}')
        Write-Seed $suite 'update-planner\Reports\update-plan-1.html' '<html>plan</html>'
        Write-Seed $suite 'update-planner\Logs\update-planner-actions.jsonl' "{`"a`":1}`n"
        Write-Seed $suite 'device-inspector\DeviceInspector.prefs.json' ('{"SiteCode":"' + $SiteCode + '","SMSProvider":"cm01.example.com","LastDevice":"CLIENT01"}')
        Write-Seed $suite 'device-inspector\Reports\di-1.html' '<html>di</html>'
        Write-Seed $suite 'device-inspector\Logs\DeviceInspector-actions.log' 'action'
        Write-Seed $suite 'collection-manager\CollectionManager.prefs.json' ('{"SiteCode":"' + $SiteCode + '","SMSProvider":"cm01.example.com"}')
        Write-Seed $suite 'collection-manager\Reports\c1.csv' 'c'
        Write-Seed $suite 'collection-and-compliance-manager\CCM.prefs.json' ('{"SiteCode":"' + $SiteCode + '"}')
        Write-Seed $suite 'maintenance-window-manager\MaintWindowMgr.prefs.json' ('{"SiteCode":"' + $SiteCode + '"}')
        Write-Seed $suite 'maintenance-window-manager\Reports\m1.csv' 'm'
        Write-Seed $suite 'dp-content-manager\DPContentMgr.prefs.json' ('{"SiteCode":"' + $SiteCode + '"}')
        Write-Seed $suite 'dp-content-manager\Reports\d1.csv' 'd'
        Write-Seed $suite 'pivots-and-scripts\Library\snippet.ps1' 'Get-Date'
        Write-Seed $local 'AppPackager\app-history.json' '{"package-chrome":{"LastChecked":"2026-04-19T17:00:00Z","LastKnownVersion":"140.0","LastCmChecked":"2026-04-19T17:00:00Z","LastCmVersion":"139.0"}}'
        Write-Seed $local 'AppPackager\CheckConfigMgrResult.csv' "App,Version,ConfigMgrVersion,Source`nchrome,140.0,139.0,CM`n"
        Write-Seed $local 'AppPackager\CheckConfigMgrResult.json' '[{"App":"chrome"}]'
        Write-Seed $local 'AppPackager\kev-catalog.json' '{"cve":[]}'
        Write-Seed $local 'SignalRidgeLabs\PivotsAndScripts\Sessions\s1.json' ('{"SiteCode":"' + $SiteCode + '","Provider":"cm01.example.com"}')
        Write-Seed $local 'SignalRidgeLabs\PivotsAndScripts\preferences.json' '{"theme":"dark"}'
        [pscustomobject]@{ Suite = $suite; Local = $local; Data = (Join-Path $Temp 'AppPackagerData') }
    }

    function Get-Tree {
        param([string]$Folder)
        $map = [ordered]@{}
        if (Test-Path $Folder) {
            foreach ($f in @(Get-ChildItem -LiteralPath $Folder -File -Recurse -Force | Sort-Object FullName)) {
                $map[$f.FullName.Substring($Folder.Length)] = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
            }
        }
        $map
    }
    function Get-ProfileText {
        param($P)
        $a = Get-Tree $P.Suite; $b = Get-Tree $P.Local
        (($a.Keys | ForEach-Object { "S$_=$($a[$_])" }) + ($b.Keys | ForEach-Object { "L$_=$($b[$_])" })) -join "`n"
    }
    function Get-TreeText { param([string]$Folder) $t = Get-Tree $Folder; ($t.Keys | ForEach-Object { "$_=$($t[$_])" }) -join "`n" }
    function Get-Times { param([string]$Folder) if (-not (Test-Path $Folder)) { return '' }; (@(Get-ChildItem -LiteralPath $Folder -File -Recurse -Force | Sort-Object FullName | ForEach-Object { "$($_.FullName)=$($_.LastWriteTimeUtc.Ticks)" })) -join "`n" }
    function Invoke-Mig {
        param($P, [switch]$DryRun, [scriptblock]$Hook, [string]$SiteCode)
        $a = @{ SuiteRoot = $P.Suite; DataRoot = $P.Data; LocalRoot = $P.Local; NowUtc = $script:Fixed; DryRun = $DryRun }
        if ($Hook) { $a['Hook'] = $Hook }
        if ($SiteCode) { $a['SiteCode'] = $SiteCode }
        Invoke-SuiteSiteMigration @a
    }
}

Describe 'Invoke-SuiteSiteMigration' {
    BeforeEach {
        $script:Temp = Join-Path ([IO.Path]::GetTempPath()) ('ap-sitemig-' + [guid]::NewGuid().ToString('N'))
        $script:P = New-LegacyProfile -Temp $script:Temp
    }
    AfterEach { if (Test-Path $script:Temp) { Remove-Item -LiteralPath $script:Temp -Recurse -Force -ErrorAction SilentlyContinue } }

    It 'dry run lists every item with scope, source, destination and hash, and writes nothing' {
        $before = Get-ProfileText $script:P
        $r = Invoke-Mig $script:P -DryRun
        $r.Outcome | Should -Be 'DryRun'
        $r.SiteCode | Should -Be 'AB1'
        Test-Path $script:P.Data | Should -BeFalse
        Get-ProfileText $script:P | Should -Be $before
        foreach ($i in @($r.Items | Where-Object { $_.Status -eq 'Planned' })) {
            $i.Scope | Should -Be 'site'
            $i.Source | Should -Not -BeNullOrEmpty
            $i.Destination | Should -Not -BeNullOrEmpty
            $i.Sha256.Length | Should -Be 64
        }
        $text = Format-SuiteSiteMigrationReport -Report $r
        $text | Should -Match 'deployment-audit.jsonl'
        $text | Should -Match 'lastscan.json'
    }

    It 'copies every site file with an equal hash and leaves the old profile unchanged' {
        $before = Get-ProfileText $script:P
        $r = Invoke-Mig $script:P
        $r.Outcome | Should -Be 'Migrated'
        Get-ProfileText $script:P | Should -Be $before
        $site = Join-Path $script:P.Data 'sites\AB1'
        foreach ($i in @($r.Items | Where-Object { $_.Status -eq 'Copied' -and $_.Id -ne 'site.json' -and (Test-Path -LiteralPath $_.Source -PathType Leaf) -and $_.Id -notin 'ps.site-fields', 'ps.last-cm-version' -and $_.Id -notmatch 'prefs' -and $_.Destination -notmatch 'prefs.json$' })) {
            (Get-FileHash -LiteralPath $i.Destination).Hash | Should -Be (Get-FileHash -LiteralPath $i.Source).Hash
            $i.Sha256 | Should -Be (Get-FileHash -LiteralPath $i.Source).Hash.ToLowerInvariant()
            $i.Destination | Should -BeLike "$site*"
        }
        $pairs = @(
            @('Suite', 'site-hygiene\suppressions.json', 'tools\site-hygiene\suppressions.json'),
            @('Suite', 'site-hygiene\History\metrics-history.csv', 'tools\site-hygiene\history\metrics-history.csv'),
            @('Suite', 'deployment-helper\Rings\runs\run-001.json', 'tools\deployment-helper\rings\runs\run-001.json'),
            @('Suite', 'deployment-helper\Rollouts\roll-1.json', 'tools\deployment-helper\rollouts\roll-1.json'),
            @('Suite', 'deployment-helper\Logs\deployment-audit.jsonl', 'tools\deployment-helper\deployment-audit.jsonl'),
            @('Suite', 'update-planner\Reports\update-plan-1.html', 'tools\update-planner\reports\update-plan-1.html'),
            @('Local', 'AppPackager\CheckConfigMgrResult.csv', 'results\CheckConfigMgrResult.csv'),
            @('Local', 'SignalRidgeLabs\PivotsAndScripts\Sessions\s1.json', 'tools\pivots-and-scripts\sessions\s1.json')
        )
        foreach ($p in $pairs) {
            $src = Join-Path $script:P.($p[0]) $p[1]
            (Get-FileHash -LiteralPath (Join-Path $site $p[2])).Hash | Should -Be (Get-FileHash -LiteralPath $src).Hash
        }
        Test-Path (Join-Path $site 'site.json') | Should -BeTrue
        Test-Path (Join-Path $site 'migration.json') | Should -BeTrue
        $settings = Get-Content (Join-Path $site 'settings.json') -Raw | ConvertFrom-Json
        $settings.ProviderMachineName | Should -Be 'cm01.example.com'
        $settings.SMSProvider | Should -Be 'cm01.example.com'
        $settings.VersionMonitor.ServerFQDN | Should -Be 'cm01.example.com'
        $settings.PSObject.Properties.Name | Should -Not -Contain 'Theme'
        $state = Get-Content (Join-Path $site 'state\app-state.json') -Raw | ConvertFrom-Json
        $state.'package-chrome'.LastCmVersion | Should -Be '139.0'
        $state.'package-chrome'.PSObject.Properties.Name | Should -Not -Contain 'LastKnownVersion'
        $prefs = Get-Content (Join-Path $site 'tools\update-planner\prefs.json') -Raw | ConvertFrom-Json
        $prefs.Waves | Should -Contain 'COL00001|Wave 1'
        $prefs.PSObject.Properties.Name | Should -Not -Contain 'Spacing'
        (Get-Content (Join-Path $site 'tools\deployment-helper\prefs.json') -Raw) | Should -Not -Match 'DeploymentAuditLogPath'
        (Get-Content (Join-Path $site 'site.json') -Raw | ConvertFrom-Json).migratedFrom | Should -Be 'legacy-single-site'
    }

    It 'keeps global items in place and puts no secret into a site folder' {
        $r = Invoke-Mig $script:P
        $all = (Get-ChildItem -LiteralPath (Join-Path $script:P.Data 'sites') -File -Recurse | ForEach-Object { [IO.File]::ReadAllText($_.FullName) }) -join "`n"
        foreach ($s in $script:Secrets) { $all | Should -Not -Match ([regex]::Escape($s)) }
        ($r.Items | Where-Object { $_.Id -eq 'ps.secrets-dpapi' }).Status | Should -Be 'SecretNotCopied'
        ($r.Items | Where-Object { $_.Id -eq 'suite.launcher-ui' }).Status | Should -Be 'GlobalStays'
        Test-Path (Join-Path $script:P.Data 'sites\AB1\tools\deployment-helper\Templates') | Should -BeFalse
        Test-Path (Join-Path $script:P.Data 'sites\AB1\tools\pivots-and-scripts\Library') | Should -BeFalse
        Test-Path (Join-Path $script:P.Data 'sites\AB1\tools\pivots-and-scripts\library') | Should -BeFalse
    }

    It 'changes nothing on a second run and says so' {
        [void](Invoke-Mig $script:P)
        $tree = Get-TreeText $script:P.Data
        $times = Get-Times $script:P.Data
        $again = Invoke-Mig $script:P
        $again.Outcome | Should -Be 'NothingChanged'
        @($again.Items | Where-Object { $_.Status -eq 'Copied' }).Count | Should -Be 0
        @($again.Items | Where-Object { $_.Status -eq 'AlreadyDone' }).Count | Should -BeGreaterThan 10
        Get-TreeText $script:P.Data | Should -Be $tree
        Get-Times $script:P.Data | Should -Be $times
    }

    It 'resumes after a crash after any item to the same result as a clean run' {
        $clean = Invoke-Mig $script:P
        $cleanTree = Get-TreeText $script:P.Data
        $count = @($clean.Items | Where-Object { $_.Status -eq 'Copied' -and $_.Id -ne 'site.json' }).Count
        Remove-Item -LiteralPath $script:P.Data -Recurse -Force
        $before = Get-ProfileText $script:P
        for ($k = 1; $k -le $count; $k++) {
            $script:n = 0; $script:k = $k
            { Invoke-Mig $script:P -Hook { param($stage, $dest) if ($stage -eq 'item-done') { $script:n++; if ($script:n -eq $script:k) { throw 'simulated crash' } } } } | Should -Throw 'simulated crash'
            Get-ProfileText $script:P | Should -Be $before
            $resumed = Invoke-Mig $script:P
            @($resumed.Items | Where-Object { $_.Status -in 'Conflict', 'Failed' }).Count | Should -Be 0
            Get-TreeText $script:P.Data | Should -Be $cleanTree
            (Invoke-Mig $script:P).Outcome | Should -Be 'NothingChanged'
            Remove-Item -LiteralPath $script:P.Data -Recurse -Force
        }
    }

    It 'leaves no partial file at the destination after a crash in the middle of a copy' {
        $before = Get-ProfileText $script:P
        $script:crashed = $null
        { Invoke-Mig $script:P -Hook { param($stage, $dest) if ($stage -eq 'temp-written' -and $dest -like '*suppressions.json') { $script:crashed = $dest; throw 'simulated crash' } } } | Should -Throw
        $script:crashed | Should -Not -BeNullOrEmpty
        Test-Path $script:crashed | Should -BeFalse
        Test-Path ($script:crashed + '.migrating') | Should -BeTrue
        Get-ProfileText $script:P | Should -Be $before
        $r = Invoke-Mig $script:P
        @($r.Items | Where-Object { $_.Status -in 'Conflict', 'Failed' }).Count | Should -Be 0
        Test-Path ($script:crashed + '.migrating') | Should -BeFalse
        (Get-FileHash $script:crashed).Hash | Should -Be (Get-FileHash (Join-Path $script:P.Suite 'site-hygiene\suppressions.json')).Hash
    }

    It 'keeps a destination with different content, reports it, and still copies the rest' {
        $dest = Join-Path $script:P.Data 'sites\AB1\tools\site-hygiene\suppressions.json'
        Write-Seed $script:P.Data 'sites\AB1\tools\site-hygiene\suppressions.json' '{"suppressed":["OTHER"]}'
        $existing = (Get-FileHash $dest).Hash
        $before = Get-ProfileText $script:P
        $r = Invoke-Mig $script:P
        (Get-FileHash $dest).Hash | Should -Be $existing
        Get-ProfileText $script:P | Should -Be $before
        @($r.Items | Where-Object { $_.Status -eq 'Conflict' }).Count | Should -Be 1
        $r.Outcome | Should -Be 'MigratedWithConflicts'
        Test-Path (Join-Path $script:P.Data 'sites\AB1\tools\site-hygiene\lastscan.json') | Should -BeTrue
        (Invoke-Mig $script:P).Outcome | Should -Be 'NothingChangedWithConflicts'
        (Get-FileHash $dest).Hash | Should -Be $existing
    }

    It 'takes one source for a destination with two old names, and does not bring a removed copy back from the other' {
        Write-Seed $script:P.Suite 'site-hygiene\suppressions.json' '{"suppressed":["PLAIN"]}'
        Write-Seed $script:P.Suite 'site-hygiene\SiteHygiene.suppressions.json' '{"suppressed":["PREFIXED"]}'
        $dest = Join-Path $script:P.Data 'sites\AB1\tools\site-hygiene\suppressions.json'
        $first = Invoke-Mig $script:P
        $first.Outcome | Should -Be 'Migrated'
        [IO.File]::ReadAllText($dest) | Should -Match 'PREFIXED'
        @($first.Items | Where-Object { $_.Destination -eq $dest }).Count | Should -Be 1
        Remove-Item -LiteralPath $dest
        $again = Invoke-Mig $script:P
        Test-Path -LiteralPath $dest | Should -BeFalse
        @($again.Items | Where-Object { $_.Destination -eq $dest -and $_.Status -eq 'SourceChanged' }).Count | Should -Be 1
    }

    Context 'a full run after the run of the launcher alone, with no PowerShell app preferences' {
        BeforeEach {
            Remove-Item -LiteralPath (Join-Path $script:P.Suite 'app-packager\AppPackager.preferences.json')
            $script:Settings = Join-Path $script:P.Data 'sites\AB1\settings.json'
            $script:Journal = Join-Path $script:P.Data 'sites\AB1\migration.json'
            $script:Narrow = @{ SuiteRoot = $script:P.Suite; DataRoot = $script:P.Data; LocalRoot = $script:P.Local; NowUtc = $script:Fixed; Tool = 'app-packager-suite' }
            [void](Invoke-SuiteSiteMigration @script:Narrow)
            function script:Get-SiteJson { Get-Content -LiteralPath $script:Settings -Raw | ConvertFrom-Json }
            function script:Set-SiteJson { param($Object) [IO.File]::WriteAllText($script:Settings, ($Object | ConvertTo-Json -Depth 6)) }
            function script:Get-SettingsItem { param($Report) @($Report.Items | Where-Object { $_.Destination -eq $script:Settings })[0] }
            function script:Remove-JournalKey {
                $m = Get-Content -LiteralPath $script:Journal -Raw | ConvertFrom-Json
                foreach ($i in $m.items) { $i.PSObject.Properties.Remove('keys') }
                [IO.File]::WriteAllText($script:Journal, ($m | ConvertTo-Json -Depth 6))
            }
        }

        It 'records the keys of the launcher alone' {
            (Get-SiteJson).PSObject.Properties.Name | Should -Not -Contain 'VersionMonitor'
            $entry = @((Get-Content -LiteralPath $script:Journal -Raw | ConvertFrom-Json).items | Where-Object { $_.destination -eq $script:Settings })[0]
            @($entry.keys) | Should -Be @('SiteCode', 'SMSProvider')
        }

        It 'adds the Version Monitor keys, and keeps a launcher key that the user removed or changed (<Record>)' -ForEach @(
            @{ Record = 'record with keys'; Strip = $false }
            @{ Record = 'record of an earlier release, without keys'; Strip = $true }
        ) {
            if ($Strip) { Remove-JournalKey }
            Set-SiteJson ([pscustomobject]@{ SiteCode = 'AB1' })
            $full = Invoke-Mig $script:P
            (Get-SettingsItem $full).Status | Should -Be 'Copied'
            (Get-SettingsItem $full).Detail | Should -Be 'adds keys: VersionMonitor'
            (Get-SiteJson).VersionMonitor.ServerFQDN | Should -Be 'cm01.example.com'
            (Get-SiteJson).PSObject.Properties.Name | Should -Not -Contain 'SMSProvider'
            $tree = Get-TreeText $script:P.Data
            (Get-SettingsItem (Invoke-Mig $script:P)).Status | Should -Be 'SourceChanged'
            Get-TreeText $script:P.Data | Should -Be $tree
        }

        It 'keeps a migrated Version Monitor value that the user removed, also after a later run of the launcher' {
            [void](Invoke-Mig $script:P)
            [void](Invoke-SuiteSiteMigration @script:Narrow)
            Set-SiteJson ([pscustomobject]@{ SiteCode = 'AB1'; SMSProvider = 'cm09.example.com' })
            $text = [IO.File]::ReadAllText($script:Settings)
            (Get-SettingsItem (Invoke-Mig $script:P)).Status | Should -Be 'SourceChanged'
            [IO.File]::ReadAllText($script:Settings) | Should -BeExactly $text
        }

        It 'writes only the Version Monitor keys when the user removed the copied settings file' {
            Remove-Item -LiteralPath $script:Settings
            (Get-SettingsItem (Invoke-Mig $script:P)).Status | Should -Be 'Copied'
            @((Get-SiteJson).PSObject.Properties.Name) | Should -Be @('VersionMonitor')
        }

        It 'reports another Version Monitor value in the site file as a conflict and writes nothing' {
            Set-SiteJson ([pscustomobject]@{ SiteCode = 'AB1'; SMSProvider = 'cm01.example.com'; VersionMonitor = @{ ServerFQDN = 'cm09.example.com' } })
            $text = [IO.File]::ReadAllText($script:Settings)
            $item = Get-SettingsItem (Invoke-Mig $script:P)
            $item.Status | Should -Be 'Conflict'
            $item.Detail | Should -Match 'VersionMonitor'
            [IO.File]::ReadAllText($script:Settings) | Should -BeExactly $text
        }

        It 'adds the preference keys of the PowerShell app, and keeps a launcher key that the user removed' {
            Set-SiteJson ([pscustomobject]@{ SiteCode = 'AB1' })
            Write-Seed $script:P.Suite 'app-packager\AppPackager.preferences.json' '{"SiteCode":"AB1","FileShareRoot":"\\\\files.example.com\\content$"}'
            (Get-SettingsItem (Invoke-Mig $script:P)).Status | Should -Be 'Copied'
            (Get-SiteJson).FileShareRoot | Should -Be '\\files.example.com\content$'
            (Get-SiteJson).VersionMonitor.ServerFQDN | Should -Be 'cm01.example.com'
            (Get-SiteJson).PSObject.Properties.Name | Should -Not -Contain 'SMSProvider'
        }
    }

    Context 'a first full run with PowerShell app preferences, over a journal record without keys' {
        BeforeEach {
            $script:Settings = Join-Path $script:P.Data 'sites\AB1\settings.json'
            $script:Journal = Join-Path $script:P.Data 'sites\AB1\migration.json'
            $script:Narrow = @{ SuiteRoot = $script:P.Suite; DataRoot = $script:P.Data; LocalRoot = $script:P.Local; NowUtc = $script:Fixed; Tool = 'app-packager-suite' }
            function script:Get-SiteJson { Get-Content -LiteralPath $script:Settings -Raw | ConvertFrom-Json }
            function script:Set-SiteJson { param($Object) [IO.File]::WriteAllText($script:Settings, ($Object | ConvertTo-Json -Depth 6)) }
            function script:Get-SettingsItem { param($Report) @($Report.Items | Where-Object { $_.Destination -eq $script:Settings })[0] }
            function script:Get-JournalItem { @((Get-Content -LiteralPath $script:Journal -Raw | ConvertFrom-Json).items | Where-Object { $_.destination -eq $script:Settings }) }
            function script:Set-Journal {
                param($Items)
                [IO.File]::WriteAllText($script:Journal, ([pscustomobject]@{ schemaVersion = 1; kind = 'legacy-single-site'; startedUtc = '2026-11-20T08:00:00Z'; completedUtc = '2026-11-20T08:00:00Z'; items = @($Items) } | ConvertTo-Json -Depth 6))
            }
            function script:Remove-JournalKey {
                $items = @((Get-Content -LiteralPath $script:Journal -Raw | ConvertFrom-Json).items)
                foreach ($i in $items) { $i.PSObject.Properties.Remove('keys') }
                Set-Journal $items
            }
            function script:New-ApdRecord {
                param([string]$Id, [string]$Source, [string]$Destination)
                [pscustomobject]@{ id = $Id; source = (Join-Path $script:Temp $Source); destination = $Destination; sha256 = ('0' * 64) }
            }
        }

        It 'keeps a launcher key that the user <Change>' -ForEach @(
            @{ Change = 'removed (SMSProvider)'; Site = @{ SiteCode = 'AB1' }; Key = 'SMSProvider'; Value = $null }
            @{ Change = 'changed (SMSProvider)'; Site = @{ SiteCode = 'AB1'; SMSProvider = 'cm09.example.com' }; Key = 'SMSProvider'; Value = 'cm09.example.com' }
            @{ Change = 'removed (SiteCode)'; Site = @{ SMSProvider = 'cm01.example.com' }; Key = 'SiteCode'; Value = $null }
        ) {
            [void](Invoke-SuiteSiteMigration @script:Narrow)
            Remove-JournalKey
            Set-SiteJson ([pscustomobject]$Site)
            $item = Get-SettingsItem (Invoke-Mig $script:P)
            $item.Status | Should -Be 'Copied'
            $item.Detail | Should -Not -Match $Key
            (Get-SiteJson).FileShareRoot | Should -Be '\\files.example.com\content$'
            (Get-SiteJson).VersionMonitor.ServerFQDN | Should -Be 'cm01.example.com'
            if ($null -eq $Value) { (Get-SiteJson).PSObject.Properties.Name | Should -Not -Contain $Key }
            else { (Get-SiteJson).$Key | Should -Be $Value }
            $tree = Get-TreeText $script:P.Data
            (Get-SettingsItem (Invoke-Mig $script:P)).Status | Should -Be 'SourceChanged'
            Get-TreeText $script:P.Data | Should -Be $tree
        }

        It 'keeps SiteCode that the user removed in a later run of the launcher, over a record of the app preferences' {
            [void](Invoke-Mig $script:P)
            Remove-JournalKey
            Set-SiteJson ([pscustomobject]@{ SMSProvider = 'cm01.example.com' })
            $text = [IO.File]::ReadAllText($script:Settings)
            (Get-SettingsItem (Invoke-SuiteSiteMigration @script:Narrow)).Status | Should -Be 'SourceChanged'
            [IO.File]::ReadAllText($script:Settings) | Should -BeExactly $text
            (Get-SiteJson).PSObject.Properties.Name | Should -Not -Contain 'SiteCode'
        }

        It 'keeps the record of the app preferences when the launcher run adds its own, and does not restore SiteCode' {
            [void](Invoke-Mig $script:P)
            Remove-JournalKey
            Set-SiteJson ([pscustomobject]@{ SMSProvider = 'cm01.example.com'; FileShareRoot = '\files.example.com\content$' })
            Write-Seed $script:P.Suite 'app-packager-suite\suite.settings.json' '{"SMSProvider":"cm01.example.com"}'
            $item = Get-SettingsItem (Invoke-SuiteSiteMigration @script:Narrow -SiteCode 'AB1')
            $item.Status | Should -Be 'AlreadyDone'
            $records = @(Get-JournalItem)
            @($records.id) | Should -Be @('ps.site-fields', 'ps.site-fields')
            @($records | Where-Object { $_.source -match 'AppPackager\.preferences\.json$' })[0].PSObject.Properties.Name | Should -Not -Contain 'keys'
            @($records | Where-Object { $_.source -match 'suite\.settings\.json$' })[0].keys | Should -Be @('SMSProvider')
            (Get-SettingsItem (Invoke-Mig $script:P)).Detail | Should -Be 'adds keys: VersionMonitor'
            (Get-SiteJson).PSObject.Properties.Name | Should -Not -Contain 'SiteCode'
            (Get-SiteJson).PSObject.Properties.Name | Should -Not -Contain 'ProviderMachineName'
        }

        It 'copies the Version Monitor keys that a record without keys never copied (launcher run between: <Launcher>)' -ForEach @(
            @{ Launcher = $false }
            @{ Launcher = $true }
        ) {
            $monitor = Join-Path $script:P.Suite 'app-packager\VersionMonitor\monitor-config.json'
            $monitorText = [IO.File]::ReadAllText($monitor)
            Remove-Item -LiteralPath $monitor
            [void](Invoke-Mig $script:P)
            Remove-JournalKey
            (Get-SiteJson).PSObject.Properties.Name | Should -Not -Contain 'VersionMonitor'
            if ($Launcher) { [void](Invoke-SuiteSiteMigration @script:Narrow) }
            [IO.File]::WriteAllText($monitor, $monitorText)
            $item = Get-SettingsItem (Invoke-Mig $script:P)
            $item.Status | Should -Be 'Copied'
            $item.Detail | Should -Be 'adds keys: VersionMonitor'
            (Get-SiteJson).VersionMonitor.ServerFQDN | Should -Be 'cm01.example.com'
        }

        It 'copies SMSProvider that a record of the app preferences never copied, in the first run of the launcher with it' {
            Write-Seed $script:P.Suite 'app-packager-suite\suite.settings.json' '{"SiteCode":"AB1"}'
            [void](Invoke-Mig $script:P)
            Remove-JournalKey
            (Get-SiteJson).PSObject.Properties.Name | Should -Not -Contain 'SMSProvider'
            Write-Seed $script:P.Suite 'app-packager-suite\suite.settings.json' '{"SiteCode":"AB1","SMSProvider":"cm01.example.com"}'
            $item = Get-SettingsItem (Invoke-SuiteSiteMigration @script:Narrow)
            $item.Status | Should -Be 'Copied'
            $item.Detail | Should -Be 'adds keys: SMSProvider'
            (Get-SiteJson).SMSProvider | Should -Be 'cm01.example.com'
        }

        It 'takes nothing about SMSProvider from a record of APD, and keeps that record beside its own' {
            $results = Join-Path $script:P.Data 'sites\AB1\results\CheckConfigMgrResult.csv'
            Write-Seed $script:P.Data 'sites\AB1\settings.json' '{"SiteCode":"AB1","ProviderMachine":"cm01.example.com"}'
            Write-Seed $script:P.Data 'sites\AB1\results\CheckConfigMgrResult.csv' ([IO.File]::ReadAllText((Join-Path $script:P.Local 'AppPackager\CheckConfigMgrResult.csv')))
            Set-Journal @((New-ApdRecord 'settings' 'Apd\settings.json' $script:Settings), (New-ApdRecord 'check-cm-result' 'Apd\CheckConfigMgrResult.csv' $results))
            (Get-SettingsItem (Invoke-Mig $script:P)).Status | Should -Be 'Copied'
            (Get-SiteJson).SMSProvider | Should -Be 'cm01.example.com'
            @((Get-JournalItem).id) | Should -Be @('ps.site-fields', 'settings')
            $items = @((Get-Content -LiteralPath $script:Journal -Raw | ConvertFrom-Json).items | Where-Object { $_.destination -eq $results })
            @($items.id) | Should -Be @('check-cm-result', 'ps.check-cm-result')
            $tree = Get-TreeText $script:P.Data
            [void](Invoke-Mig $script:P)
            Get-TreeText $script:P.Data | Should -Be $tree
        }

        It 'replaces its own record of the same source and leaves the record of APD' {
            [void](Invoke-Mig $script:P)
            $own = @((Get-Content -LiteralPath $script:Journal -Raw | ConvertFrom-Json).items)
            Set-Journal ($own + @(New-ApdRecord 'settings' 'Apd\settings.json' $script:Settings))
            Remove-JournalKey
            Set-SiteJson ([pscustomobject]@{ SiteCode = 'AB1' })
            [void](Invoke-Mig $script:P)
            $records = @(Get-JournalItem)
            @($records.id) | Should -Be @('ps.site-fields', 'settings')
            $records[0].source | Should -Match 'AppPackager\.preferences\.json$'
            @($records[0].keys) | Should -Contain 'SMSProvider'
            $records[1].PSObject.Properties.Name | Should -Not -Contain 'keys'
            (Get-SiteJson).PSObject.Properties.Name | Should -Not -Contain 'SMSProvider'
        }
    }

    It 'copies Version Monitor keys that appear after the first full run' {
        $monitor = Join-Path $script:P.Suite 'app-packager\VersionMonitor\monitor-config.json'
        $text = [IO.File]::ReadAllText($monitor)
        Remove-Item -LiteralPath $monitor
        [void](Invoke-Mig $script:P)
        $dest = Join-Path $script:P.Data 'sites\AB1\settings.json'
        (Get-Content -LiteralPath $dest -Raw) | Should -Not -Match 'VersionMonitor'
        [IO.File]::WriteAllText($monitor, $text)
        @((Invoke-Mig $script:P).Items | Where-Object { $_.Destination -eq $dest })[0].Status | Should -Be 'Copied'
        (Get-Content -LiteralPath $dest -Raw | ConvertFrom-Json).VersionMonitor.ServerFQDN | Should -Be 'cm01.example.com'
    }

    It 'reports a source that changed after the copy and does not overwrite the copy' {
        [void](Invoke-Mig $script:P)
        $dest = Join-Path $script:P.Data 'sites\AB1\tools\site-hygiene\lastscan.json'
        $h = (Get-FileHash $dest).Hash
        Write-Seed $script:P.Suite 'site-hygiene\lastscan.json' '{"scanned":"2026-11-21"}'
        $again = Invoke-Mig $script:P
        @($again.Items | Where-Object { $_.Status -eq 'SourceChanged' -and $_.Destination -eq $dest }).Count | Should -Be 1
        (Get-FileHash $dest).Hash | Should -Be $h
    }

    It 'reports a file that another app copied to the same destination as a conflict, not a changed source' {
        [void](Invoke-Mig $script:P)
        $mp = Join-Path $script:P.Data 'sites\AB1\migration.json'
        $m = Get-Content $mp -Raw | ConvertFrom-Json
        foreach ($i in $m.items) { if ($i.destination -like '*CheckConfigMgrResult.csv') { $i.source = 'C:\other-app\CheckConfigMgrResult.csv' } }
        [IO.File]::WriteAllText($mp, ($m | ConvertTo-Json -Depth 6))
        Write-Seed $script:P.Local 'AppPackager\CheckConfigMgrResult.csv' "App,Version`nother,1`n"
        $r = Invoke-Mig $script:P
        $c = @($r.Items | Where-Object { $_.Destination -like '*results\CheckConfigMgrResult.csv' })
        $c.Count | Should -Be 1
        $c[0].Status | Should -Be 'Conflict'
    }

    It 'stops when a copy does not match its source and the old files stay' {
        $before = Get-ProfileText $script:P
        $r = Invoke-Mig $script:P -Hook { param($stage, $dest) if ($stage -eq 'temp-written' -and $dest -like '*lastscan.json') { [IO.File]::AppendAllText($dest + '.migrating', 'corrupt') } }
        $r.Outcome | Should -Be 'Failed'
        $failed = @($r.Items | Where-Object { $_.Status -eq 'Failed' })
        $failed.Count | Should -Be 1
        Test-Path $failed[0].Destination | Should -BeFalse
        Test-Path ($failed[0].Destination + '.migrating') | Should -BeFalse
        Get-ProfileText $script:P | Should -Be $before
    }

    It 'merges a settings file written by another app and keeps its keys' {
        Write-Seed $script:P.Data 'sites\AB1\settings.json' '{"SiteCode":"AB1","ProviderMachine":"cm01.example.com","FromApd":{"a":1}}'
        $r = Invoke-Mig $script:P
        $r.Outcome | Should -Be 'Migrated'
        $m = Get-Content (Join-Path $script:P.Data 'sites\AB1\settings.json') -Raw | ConvertFrom-Json
        $m.FromApd.a | Should -Be 1
        $m.ProviderMachineName | Should -Be 'cm01.example.com'
        $tree = Get-TreeText $script:P.Data
        (Invoke-Mig $script:P).Outcome | Should -Be 'NothingChanged'
        Get-TreeText $script:P.Data | Should -Be $tree
    }

    It 'reports a settings key with another value as a conflict and does not write the file' {
        Write-Seed $script:P.Data 'sites\AB1\settings.json' '{"FileShareRoot":"other.example.com-share"}'
        $dest = Join-Path $script:P.Data 'sites\AB1\settings.json'
        $h = (Get-FileHash $dest).Hash
        $r = Invoke-Mig $script:P
        (Get-FileHash $dest).Hash | Should -Be $h
        $c = @($r.Items | Where-Object { $_.Status -eq 'Conflict' })
        $c.Count | Should -Be 1
        $c[0].Detail | Should -Match 'FileShareRoot'
    }

    It 'does not copy a source that is configured for another site' {
        Write-Seed $script:P.Suite 'collection-manager\CollectionManager.prefs.json' '{"SiteCode":"CD2","SMSProvider":"cm02.example.com"}'
        $r = Invoke-Mig $script:P
        $b = @($r.Items | Where-Object { $_.Status -eq 'Blocked' -and $_.Id -eq 'suite.collection-manager' })
        $b.Count | Should -Be 1
        $b[0].Detail | Should -Match 'CD2'
        Test-Path (Join-Path $script:P.Data 'sites\AB1\tools\collection-manager\prefs.json') | Should -BeFalse
    }

    It 'blocks a Pivots session that names another site and copies the others' {
        Write-Seed $script:P.Local ('SignalRidgeLabs\PivotsAndScripts\Sessions\s2.json') '{"SiteCode":"CD2","Provider":"cm02.example.com"}'
        $r = Invoke-Mig $script:P
        $s2 = @($r.Items | Where-Object { $_.Source -like '*s2.json' })
        $s2.Count | Should -Be 1
        $s2[0].Status | Should -Be 'Blocked'
        $s2[0].Detail | Should -Match 'CD2'
        Test-Path (Join-Path $script:P.Data 'sites\AB1\tools\pivots-and-scripts\sessions\s2.json') | Should -BeFalse
        Test-Path (Join-Path $script:P.Data 'sites\AB1\tools\pivots-and-scripts\sessions\s1.json') | Should -BeTrue
    }

    It 'gives a Pivots session with no site field to the site of the Pivots preferences' {
        Write-Seed $script:P.Local 'SignalRidgeLabs\PivotsAndScripts\preferences.json' '{"SiteCode":"CD2","SMSProvider":"cm02.example.com"}'
        Write-Seed $script:P.Local 'SignalRidgeLabs\PivotsAndScripts\Sessions\s3.json' '{"ID":"s3"}'
        Write-Seed $script:P.Local 'SignalRidgeLabs\PivotsAndScripts\Sessions\s4.json' '{"ID":"s4","SiteCode":"AB1"}'
        $r = Invoke-Mig $script:P
        $s3 = @($r.Items | Where-Object { $_.Source -like '*s3.json' })
        $s3.Status | Should -Be 'Blocked'
        Test-Path (Join-Path $script:P.Data 'sites\AB1\tools\pivots-and-scripts\sessions\s3.json') | Should -BeFalse
        Test-Path (Join-Path $script:P.Data 'sites\AB1\tools\pivots-and-scripts\sessions\s4.json') | Should -BeTrue
    }

    It 'keeps the state of a packager whose name looks like a secret name' {
        Write-Seed $script:P.Local 'AppPackager\app-history.json' '{"package-1password":{"LastCmVersion":"8.1"},"package-secretserver":{"LastCmVersion":"2.0"}}'
        [void](Invoke-Mig $script:P)
        $st = Get-Content (Join-Path $script:P.Data 'sites\AB1\state\app-state.json') -Raw | ConvertFrom-Json
        $st.'package-secretserver'.LastCmVersion | Should -Be '2.0'
    }

    It 'does not put the launcher values of another site into this site when -SiteCode names a different site' {
        $r = Invoke-Mig $script:P -SiteCode 'EF3'
        $b = @($r.Items | Where-Object { $_.Status -eq 'Blocked' -and $_.Id -eq 'suite.launcher-site' })
        $b.Count | Should -Be 1
        $sj = Get-Content (Join-Path $script:P.Data 'sites\EF3\settings.json') -Raw -ErrorAction SilentlyContinue
        if ($sj) { $sj | Should -Not -Match 'cm01.example.com' }
    }

    It 'takes the site code from the parameter, in upper case' {
        $r = Invoke-Mig $script:P -SiteCode 'ab1'
        $r.SiteCode | Should -Be 'AB1'
        Test-Path (Join-Path $script:P.Data 'sites\AB1') | Should -BeTrue
    }

    It 'migrates what exists when the profile has only some stores' {
        $t2 = Join-Path $script:Temp 'small'
        Write-Seed $t2 'AppPackagerSuite\app-packager-suite\suite.settings.json' '{"SiteCode":"CD2","SMSProvider":""}'
        $p2 = [pscustomobject]@{ Suite = (Join-Path $t2 'AppPackagerSuite'); Local = (Join-Path $t2 'Local'); Data = (Join-Path $t2 'Data') }
        $r = Invoke-Mig $p2
        $r.Outcome | Should -Be 'Migrated'
        Test-Path (Join-Path $p2.Data 'sites\CD2\settings.json') | Should -BeTrue
        Test-Path (Join-Path $p2.Data 'sites\CD2\results') | Should -BeFalse
        (Invoke-Mig $p2).Outcome | Should -Be 'NothingChanged'
    }

    It 'every ps and suite entry of the scope manifest is accounted for with the right scope' {
        $ids = @{}
        foreach ($e in $script:Manifest.entries) {
            if ($e.app -eq 'apd') { continue }
            $ids[$e.id] = $e.scope
        }
        # The module lists, read from the migration report of a full profile.
        $r = Invoke-Mig $script:P
        $reported = @{}
        foreach ($i in $r.Items) { if ($i.Scope -ne 'site' -or $i.Id -like 'suite.handoff*') { $reported[$i.Id] = $i.Scope } }
        foreach ($id in $ids.Keys) {
            if ($ids[$id] -eq 'site') { continue }
            $reported.ContainsKey($id) | Should -BeTrue -Because "$id ($($ids[$id])) must be reported as $($ids[$id])"
            $reported[$id] | Should -Be $ids[$id]
        }
        $siteIds = @($ids.Keys | Where-Object { $ids[$_] -eq 'site' })
        $handled = @($r.Items | ForEach-Object { $_.Id }) + @('ps.site-names', 'ps.share-root', 'ps.version-monitor', 'suite.launcher-site')
        foreach ($id in $siteIds) { $handled | Should -Contain $id -Because "$id is a site entry and the migration must handle it" }
    }
}

Describe 'Invoke-SuiteSiteMigration without a site code' {
    BeforeEach { $script:Temp = Join-Path ([IO.Path]::GetTempPath()) ('ap-sitemig-' + [guid]::NewGuid().ToString('N')) }
    AfterEach { if (Test-Path $script:Temp) { Remove-Item -LiteralPath $script:Temp -Recurse -Force -ErrorAction SilentlyContinue } }

    It 'migrates nothing and says why (<Case>)' -ForEach @(
        @{ Case = 'no code anywhere' }
        @{ Case = 'invalid code' }
        @{ Case = 'reserved code' }
    ) {
        $p = New-LegacyProfile -Temp $script:Temp -NoCode
        $param = $null
        if ($Case -eq 'invalid code') { $param = 'TOOLONG' }
        if ($Case -eq 'reserved code') { $param = 'PRN' }
        $before = Get-ProfileText $p
        foreach ($dry in $true, $false) {
            $r = Invoke-Mig $p -DryRun:$dry -SiteCode $param
            $r.Outcome | Should -Be 'NothingMigrated'
            $r.Reason | Should -Match 'No site code is configured'
            @($r.Items).Count | Should -Be 0
            $r.SiteCode | Should -BeNullOrEmpty
        }
        Test-Path $p.Data | Should -BeFalse
        Get-ProfileText $p | Should -Be $before
    }
}

Describe 'Migration secret name list' {
    It 'pins the list text' {
        InModuleScope SuiteCommon {
            $script:SuiteMigrationSecretName | Should -BeExactly 'token|secret|password|passwd|pwd|apikey|api_key|api-key|privatekey|private_key|private-key|accesskey|access_key|access-key|authorization|connectionstring|connection_string|connection-string|credential|protected|webhook'
        }
    }
    It 'drops every secret-like name at any depth and keeps the others' {
        InModuleScope SuiteCommon {
            $node = '{"Keep":1,"Pwd":"a","Inner":{"Api-Key":"b","private_key":"c","AccessKey":"d","Authorization":"e","ConnectionString":"f","SiteCode":"AB1"}}' | ConvertFrom-Json
            $dropped = @(Remove-SuiteMigrationSecret -Node $node)
            $dropped.Count | Should -Be 6
            $node.PSObject.Properties.Name | Should -Be @('Keep', 'Inner')
            $node.Inner.PSObject.Properties.Name | Should -Be @('SiteCode')
        }
    }
}
