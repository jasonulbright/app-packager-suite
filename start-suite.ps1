# AppPackager Suite launcher: tool tiles + shared connection profile.
# Thin by design -- every tool launches as its own process; the only state
# handed across is the connection profile via environment variables
# (SUITE_CM_PROVIDER is a Connect-CMSite fallback; SUITE_CM_SITECODE is
# published for tools that opt in) and the active site in active-site.json
# of the data root (Q-112f). Each tool keeps its site data in
# sites\<SITE>\tools\<tool> and keeps the site it started with.
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    # The Windows PowerShell of the system folder, not the first powershell.exe that PATH finds.
    Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList '-NoProfile','-STA','-ExecutionPolicy','Bypass','-File',"`"$PSCommandPath`"" | Out-Null
    exit
}
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml
foreach ($dll in 'Microsoft.Xaml.Behaviors.dll','ControlzEx.dll','MahApps.Metro.dll') {
    $p = Join-Path $PSScriptRoot "Lib\$dll"
    Unblock-File -Path $p -ErrorAction SilentlyContinue
    [void][System.Reflection.Assembly]::LoadFrom($p)
}
Import-Module (Join-Path $PSScriptRoot 'SuiteCommon\SuiteCommon.psd1') -Force -DisableNameChecking

$script:SettingsPath    = Join-Path $PSScriptRoot 'suite.settings.json'
$script:WindowStatePath = Join-Path $PSScriptRoot 'suite.windowstate.json'
$global:Prefs = Read-SuiteSettings -Path $script:SettingsPath -Defaults @{
    SiteCode    = ''
    SMSProvider = ''
    DarkMode    = $true
    ToolsRoot   = ''
}

# The site. SiteCode and SMSProvider in suite.settings.json are the old single-site values: they stay in the file for one
# release and are only read here, as a last source. The site comes from active-site.json (or the environment), and the
# first start after an update copies the old values into the site folder (Resolve-SuiteToolSite, once).
# The launcher reads the file, never the environment: it sets the environment itself for the tools it starts.
$script:LauncherSite = Resolve-SuiteToolSite -Tool 'app-packager-suite' -ToolRoot $PSScriptRoot -LegacyPrefsPath $script:SettingsPath -IgnoreEnvironment
if ($script:LauncherSite.Active -and -not (Get-SuiteActiveSite -IgnoreEnvironment)) {
    [void](Set-SuiteActiveSite -SiteCode $script:LauncherSite.SiteFolder)
}

# Registry of suite tools: folder name, display name, entry script.
# Discovery is folder-presence under ToolsRoot (default: this repo's parent,
# the side-by-side checkout/extract layout every tool zip documents).
$script:ToolRegistry = @(
    @{ Folder = 'app-packager';                      Name = 'App Packager';            Script = 'start-apppackager.ps1' }
    @{ Folder = 'dp-content-manager';                Name = 'DP Content Manager';      Script = 'start-dpcontentmgr.ps1' }
    @{ Folder = 'collection-manager';                Name = 'Collection Manager';      Script = 'start-collectionmanager.ps1' }
    @{ Folder = 'deployment-helper';                 Name = 'Deployment Helper';       Script = 'start-deploymenthelper.ps1' }
    @{ Folder = 'detection-tester';                  Name = 'Detection Tester';        Script = 'start-detectiontester.ps1' }
    @{ Folder = 'installer-analysis';                Name = 'Installer Analysis';      Script = 'start-installeranalysis.ps1' }
    @{ Folder = 'maintenance-window-manager';        Name = 'Maintenance Windows';     Script = 'start-maintenancewindowmgr.ps1' }
    @{ Folder = 'collection-and-compliance-manager'; Name = 'Collection + Compliance'; Script = 'start-ccm.ps1' }
    @{ Folder = 'site-hygiene';                      Name = 'Site Hygiene';            Script = 'start-sitehygiene.ps1' }
    @{ Folder = 'pivots-and-scripts';                Name = 'Pivots and Scripts';      Script = 'start-pivotsandscripts.ps1' }
    @{ Folder = 'update-planner';                    Name = 'Update Planner';          Script = 'start-updateplanner.ps1' }
    @{ Folder = 'device-inspector';                  Name = 'Device Inspector';        Script = 'start-deviceinspector.ps1' }
    @{ Folder = 'client-health';                     Name = 'Client Health';           Script = 'start-clienthealth.ps1' }
)

function Get-SuiteToolsRoot {
    $root = [string]$global:Prefs['ToolsRoot']
    if ([string]::IsNullOrWhiteSpace($root)) { $root = Split-Path $PSScriptRoot -Parent }
    return $root
}

function Get-ToolVersion {
    param([Parameter(Mandatory)][string]$ToolDir)
    # CHANGELOG headline first ('## [1.2.3]' or '## 1.2.3'); module manifest
    # as fallback. The manifest can trail the app version (app-packager's
    # module versions independently of its releases).
    $cl = Join-Path $ToolDir 'CHANGELOG.md'
    if (Test-Path -LiteralPath $cl) {
        foreach ($line in (Get-Content -LiteralPath $cl -TotalCount 30)) {
            if ($line -match '^##\s+\[?([0-9][0-9\.]*[0-9])\]?') { return $Matches[1] }
        }
    }
    $psd1 = Get-ChildItem -Path (Join-Path $ToolDir 'Module') -Filter '*.psd1' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($psd1) {
        try { return [string](Import-PowerShellDataFile -LiteralPath $psd1.FullName).ModuleVersion } catch { $null = $_ }
    }
    return ''
}

function Get-InstalledTools {
    $root = Get-SuiteToolsRoot
    foreach ($t in $script:ToolRegistry) {
        $dir = Join-Path $root $t.Folder
        $entry = Join-Path $dir $t.Script
        if (Test-Path -LiteralPath $entry) {
            [pscustomobject]@{
                Folder  = $t.Folder
                Name    = $t.Name
                Entry   = $entry
                Version = Get-ToolVersion -ToolDir $dir
            }
        }
    }
}

function Set-LaunchEnvironment {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='Sets process-scope environment variables for child inheritance.')]
    param()
    # With a site chosen: SUITE_CM_SITECODE is the three-character code (left out for a reused code such as AB1~2, which a
    # tool would read as AB1) and APP_PACKAGER_SITE is the folder name. Without one: the old values of suite.settings.json.
    $provider = ([string]$script:LauncherSite.Provider).Trim()
    $site     = ([string]$script:LauncherSite.SiteCode).Trim()
    $folder   = ([string]$script:LauncherSite.SiteFolder).Trim()
    if (-not $script:LauncherSite.Active) {
        $provider = ([string]$global:Prefs['SMSProvider']).Trim()
        $site     = ([string]$global:Prefs['SiteCode']).Trim()
        $folder   = ''
    }
    if ($provider) { $env:SUITE_CM_PROVIDER = $provider } else { Remove-Item Env:SUITE_CM_PROVIDER -ErrorAction SilentlyContinue }
    if ($site -and (-not $folder -or $folder -ceq $site)) { $env:SUITE_CM_SITECODE = $site } else { Remove-Item Env:SUITE_CM_SITECODE -ErrorAction SilentlyContinue }
    if ($folder) { $env:APP_PACKAGER_SITE = $folder } else { Remove-Item Env:APP_PACKAGER_SITE -ErrorAction SilentlyContinue }
}

function Save-LauncherSettings {
    # Save-SuiteSettings returns $false on a failed write and never throws, so
    # the result is the only signal that the file on disk still holds the old
    # values. Message is empty after a successful write.
    param([Parameter(Mandatory)][string]$Subject)
    if (Save-SuiteSettings -Path $script:SettingsPath -Settings $global:Prefs) {
        return [pscustomobject]@{ Saved = $true; Message = '' }
    }
    $message = '{0} not saved: cannot write {1}. Close any program that holds the file, make the file and its folder writable, then try again.' -f $Subject, $script:SettingsPath
    return [pscustomobject]@{ Saved = $false; Message = $message }
}

function Save-LauncherSite {
    # Saves the site the user chose: site.json (identity and provider), active-site.json, and the provider in the site's
    # settings.json. Returns Saved, Folder and Message. A message is empty after a successful write. The old values in
    # suite.settings.json are not touched.
    param([string]$SiteText, [string]$Provider)
    $parsed = ConvertFrom-SuiteSiteFolderName -Name ([string]$SiteText).Trim()
    if (-not $parsed) {
        return [pscustomobject]@{ Saved = $false; Folder = ''; Message = 'Site not saved: the site code must be three letters or digits, for example AB1. AUX, CON, ENV, NUL, PRN and SMS are reserved.' }
    }
    # A provider belongs to one site. A new site with the provider of another site is a leftover in the box.
    $typed = ([string]$Provider).Trim()
    $known = @(Get-SuiteSiteList)
    if ($typed -and -not ($known | Where-Object { $_.FolderName -ceq $parsed.FolderName })) {
        $owner = @($known | Where-Object { $_.Providers -contains $typed } | Select-Object -First 1)
        if ($owner.Count -gt 0) {
            return [pscustomobject]@{ Saved = $false; Folder = ''; Message = ('Site not saved: the SMS Provider {0} belongs to site {1}. Enter the SMS Provider of the new site {2}.' -f $typed, $owner[0].FolderName, $parsed.FolderName) }
        }
    }
    $folder = Set-SuiteSiteIdentity -SiteCode $parsed.FolderName -Provider $Provider
    if (-not $folder) {
        return [pscustomobject]@{ Saved = $false; Folder = ''; Message = ('Site not saved: cannot write the site folder {0}. Make the folder writable, then try again.' -f (Get-SuiteSiteFolder -SiteCode $parsed.FolderName)) }
    }
    if (-not (Set-SuiteActiveSite -SiteCode $folder)) {
        return [pscustomobject]@{ Saved = $false; Folder = $folder; Message = ('Site not saved: cannot write active-site.json in {0}. Make the folder writable, then try again.' -f (Get-SuiteDataRoot)) }
    }
    $siteSettings = Join-Path (Get-SuiteSiteFolder -SiteCode $folder) 'settings.json'
    $table = ConvertTo-SuiteSettingsTable -Path $siteSettings
    $table['SiteCode'] = $parsed.SiteCode
    if (([string]$Provider).Trim()) { $table['SMSProvider'] = ([string]$Provider).Trim() }
    if (-not (Save-SuiteSettings -Path $siteSettings -Settings $table)) {
        return [pscustomobject]@{ Saved = $false; Folder = $folder; Message = ('Site not saved: cannot write {0}. Make the folder writable, then try again.' -f $siteSettings) }
    }
    return [pscustomobject]@{ Saved = $true; Folder = $folder; Message = '' }
}

function Start-SuiteTool {
    param([Parameter(Mandatory)]$Tool)
    Set-LaunchEnvironment
    Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList '-NoProfile','-STA','-ExecutionPolicy','Bypass','-File',"`"$($Tool.Entry)`"" -WorkingDirectory (Split-Path $Tool.Entry -Parent) | Out-Null
    Set-SuiteStatus ('Launched {0}.' -f $Tool.Name)
}

$mainXaml = @'
<Controls:MetroWindow
    xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
    xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
    xmlns:Controls="clr-namespace:MahApps.Metro.Controls;assembly=MahApps.Metro"
    Title="AppPackager Suite" Width="760" Height="560" MinWidth="620" MinHeight="420"
    TitleCharacterCasing="Normal" ShowIconOnTitleBar="False"
    GlowBrush="{DynamicResource MahApps.Brushes.Accent}"
    BorderThickness="1" WindowStartupLocation="CenterScreen">
    <Window.Resources>
        <ResourceDictionary>
            <ResourceDictionary.MergedDictionaries>
                <ResourceDictionary Source="pack://application:,,,/MahApps.Metro;component/Styles/Controls.xaml" />
                <ResourceDictionary Source="pack://application:,,,/MahApps.Metro;component/Styles/Fonts.xaml" />
                <ResourceDictionary Source="pack://application:,,,/MahApps.Metro;component/Styles/Themes/Dark.Steel.xaml" />
            </ResourceDictionary.MergedDictionaries>
        </ResourceDictionary>
    </Window.Resources>
    <Grid>
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <Border Grid.Row="0" Padding="14,12,14,12">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <TextBlock Grid.Column="0" Text="Site" FontSize="12" VerticalAlignment="Center"
                           Foreground="{DynamicResource MahApps.Brushes.Gray1}" Margin="0,0,6,0"/>
                <ComboBox x:Name="cmbSite" Grid.Column="1" Width="90" FontSize="12" Padding="6,3,6,3" IsEditable="True"
                          Controls:TextBoxHelper.Watermark="AB1" VerticalAlignment="Center" Margin="0,0,14,0"
                          ToolTip="Select a known site or enter a new three-character site code, then select Save."/>
                <TextBlock Grid.Column="2" Text="SMS Provider" FontSize="12" VerticalAlignment="Center"
                           Foreground="{DynamicResource MahApps.Brushes.Gray1}" Margin="0,0,6,0"/>
                <TextBox x:Name="txtProvider" Grid.Column="3" FontSize="12" Padding="6,3,6,3"
                         Controls:TextBoxHelper.Watermark="cm01.example.com" VerticalAlignment="Center" Margin="0,0,14,0"
                         ToolTip="Enter the name of the SMS Provider server of the site."/>
                <Button x:Name="btnSaveProfile" Grid.Column="4" Content="Save" MinWidth="70" Height="28"
                        Style="{DynamicResource MahApps.Styles.Button.Square.Accent}"
                        Controls:ControlsHelper.ContentCharacterCasing="Normal" Margin="0,0,14,0"
                        ToolTip="Save the site and its SMS Provider as the active site for the next tools."/>
                <TextBlock x:Name="txtThemeLabel" Grid.Column="5" Text="Dark Theme" FontSize="11"
                           VerticalAlignment="Center" Margin="0,0,6,0"/>
                <Controls:ToggleSwitch x:Name="toggleTheme" Grid.Column="6" VerticalAlignment="Center" ToolTip="Switch between the dark theme and the light theme."
                                       OnContent="" OffContent="" MinWidth="0"/>
            </Grid>
        </Border>

        <Border x:Name="pnlUpdate" Grid.Row="1" Padding="14,8,14,8" Margin="10,0,10,6" Visibility="Collapsed"
                Background="{DynamicResource MahApps.Brushes.Accent4}" BorderBrush="{DynamicResource MahApps.Brushes.Accent}" BorderThickness="1">
            <DockPanel>
                <Button x:Name="btnUpdateNow" DockPanel.Dock="Right" Content="Update" MinWidth="90" Height="28" Margin="8,0,0,0"
                        Style="{DynamicResource MahApps.Styles.Button.Square.Accent}" Controls:ControlsHelper.ContentCharacterCasing="Normal"
                        ToolTip="Download the signed installer, check it, close the launcher and install the update."/>
                <Button x:Name="btnReleaseNotes" DockPanel.Dock="Right" ToolTip="Open the release notes of the new suite version in the web browser." Content="Release Notes" MinWidth="110" Height="28" Margin="8,0,0,0"
                        Style="{DynamicResource MahApps.Styles.Button.Square}" Controls:ControlsHelper.ContentCharacterCasing="Normal"/>
                <TextBlock x:Name="txtUpdate" FontSize="12" VerticalAlignment="Center" TextWrapping="Wrap"/>
            </DockPanel>
        </Border>

        <ScrollViewer Grid.Row="2" VerticalScrollBarVisibility="Auto" Margin="10,0,10,0">
            <WrapPanel x:Name="panelTiles" Orientation="Horizontal"/>
        </ScrollViewer>

        <Border Grid.Row="3" Padding="14,6,14,6" Background="{DynamicResource MahApps.Brushes.Gray10}">
            <DockPanel>
                <Button x:Name="btnCheckUpdates" DockPanel.Dock="Right" ToolTip="Check whether a newer suite version is available." Content="Check for Updates" Height="24" Padding="8,0" Margin="12,0,0,0"
                        Style="{DynamicResource MahApps.Styles.Button.Square}" Controls:ControlsHelper.ContentCharacterCasing="Normal"/>
                <TextBlock x:Name="txtStatus" Text="Ready." VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
            </DockPanel>
        </Border>
    </Grid>
</Controls:MetroWindow>
'@

[xml]$mx = $mainXaml
$window = [System.Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $mx))
$cmbSite         = $window.FindName('cmbSite')
$txtProvider    = $window.FindName('txtProvider')
$btnSaveProfile = $window.FindName('btnSaveProfile')
$toggleTheme    = $window.FindName('toggleTheme')
$txtThemeLabel  = $window.FindName('txtThemeLabel')
$panelTiles     = $window.FindName('panelTiles')
$txtStatus      = $window.FindName('txtStatus')
$pnlUpdate      = $window.FindName('pnlUpdate')
$txtUpdate      = $window.FindName('txtUpdate')
$btnUpdateNow   = $window.FindName('btnUpdateNow')
$btnReleaseNotes = $window.FindName('btnReleaseNotes')
$btnCheckUpdates = $window.FindName('btnCheckUpdates')

function Set-SuiteStatus {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='Updates an in-window TextBlock only.')]
    param([Parameter(Mandatory)][string]$Text)
    $txtStatus.Text = $Text
    # A long text ends in an ellipsis before the button; the tooltip shows all of it.
    $txtStatus.ToolTip = $Text
}

# The footer shows the status text only. The two boxes at the top of the window
# are the place to edit the site code and the site server. The status text
# takes the shared footer style, the same in light and dark.
$footerStyle = Get-SuiteFooterStyle
$txtStatus.FontFamily = New-Object System.Windows.Media.FontFamily($footerStyle.FontFamily)
$txtStatus.FontSize   = [double]$footerStyle.FontSize
$txtStatus.FontWeight = [System.Windows.FontWeights]::($footerStyle.FontWeight)
$txtStatus.FontStyle  = [System.Windows.FontStyles]::($footerStyle.FontStyle)
$txtStatus.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, $footerStyle.Foreground)

Install-TitleBarDragFallback -Window $window

# Tiles are plain square buttons; Set-ButtonTheme themes them as the
# workflow-button set, so the launcher rides the shared palette.
$script:TileButtons = @()
$script:Tools = @(Get-InstalledTools)
foreach ($tool in $script:Tools) {
    $btn = New-Object System.Windows.Controls.Button
    $btn.Width = 168; $btn.Height = 64; $btn.Margin = '6,6,6,6'
    $btn.Style = $window.FindResource('MahApps.Styles.Button.Square')
    [MahApps.Metro.Controls.ControlsHelper]::SetContentCharacterCasing($btn, 'Normal')
    $stack = New-Object System.Windows.Controls.StackPanel
    $tbName = New-Object System.Windows.Controls.TextBlock
    $tbName.Text = $tool.Name; $tbName.FontSize = 13; $tbName.FontWeight = 'SemiBold'
    $tbName.TextAlignment = 'Center'; $tbName.TextWrapping = 'Wrap'
    $tbVer = New-Object System.Windows.Controls.TextBlock
    $tbVer.Text = if ($tool.Version) { 'v' + $tool.Version } else { '' }
    $tbVer.FontSize = 11; $tbVer.TextAlignment = 'Center'; $tbVer.Opacity = 0.7
    [void]$stack.Children.Add($tbName); [void]$stack.Children.Add($tbVer)
    $btn.Content = $stack
    $btn.Tag = $tool
    [System.Windows.Automation.AutomationProperties]::SetAutomationId($btn, 'btnTool_' + $tool.Folder)
    # Panel content leaves the button nameless to UI Automation; screen
    # readers and automation both need the explicit name.
    $accName = if ($tool.Version) { '{0} v{1}' -f $tool.Name, $tool.Version } else { $tool.Name }
    [System.Windows.Automation.AutomationProperties]::SetName($btn, $accName)
    $btn.Add_Click({ param($s, $e) Start-SuiteTool -Tool $s.Tag })
    [void]$panelTiles.Children.Add($btn)
    $script:TileButtons += $btn
}

Initialize-SuiteTheme -Window $window `
    -IsDarkGetter { [bool]$global:Prefs['DarkMode'] } `
    -WorkflowButtons $script:TileButtons `
    -OptionsButtons @($btnSaveProfile)

# The site box lists the known sites. A site with no folder yet (a code typed in the box, or the old value) shows too.
function Update-SiteChoices {
    param([string]$Select)
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($s in @(Get-SuiteSiteList)) { $names.Add([string]$s.FolderName) }
    if ($Select -and -not ($names -contains $Select)) { $names.Add($Select) }
    $cmbSite.ItemsSource = @($names.ToArray())
    $cmbSite.Text = $Select
}
if ($script:LauncherSite.Active) {
    Update-SiteChoices -Select $script:LauncherSite.SiteFolder
    $txtProvider.Text = [string]$script:LauncherSite.Provider
}
else {
    Update-SiteChoices -Select ([string]$global:Prefs['SiteCode'])
    $txtProvider.Text = [string]$global:Prefs['SMSProvider']
}

# Choosing a known site fills in its provider.
$cmbSite.Add_SelectionChanged({
    $picked = [string]$cmbSite.SelectedItem
    if (-not $picked) { return }
    $known = @(Get-SuiteSiteList | Where-Object { $_.FolderName -ceq $picked }) | Select-Object -First 1
    if ($known -and $known.Providers.Count -gt 0) { $txtProvider.Text = [string]$known.Providers[0] } else { $txtProvider.Text = '' }
})

$btnSaveProfile.Add_Click({
    $previous = [string]$script:LauncherSite.SiteFolder
    $result = Save-LauncherSite -SiteText $cmbSite.Text -Provider $txtProvider.Text
    if ($result.Saved) {
        $script:LauncherSite = Resolve-SuiteToolSite -Tool 'app-packager-suite' -ToolRoot $PSScriptRoot -LegacyPrefsPath $script:SettingsPath -NoMigration -IgnoreEnvironment
        Set-LaunchEnvironment
        Update-SiteChoices -Select $result.Folder
        $note = ' Tools you start next use it.'
        if ($previous -and $previous -cne $result.Folder) { $note = ' Tools that are already open keep site {0} until you restart them.' -f $previous }
        Set-SuiteStatus ('Connection profile saved: site {0}.{1}' -f $result.Folder, $note)
        return
    }
    Set-SuiteStatus $result.Message
    [void](Show-ThemedMessage -Owner $window -Title 'Connection Profile Not Saved' -Message $result.Message -Buttons OK -Icon Error)
})

$toggleTheme.Add_Toggled({
    $isDark = [bool]$toggleTheme.IsOn
    if ($isDark) { [void][ControlzEx.Theming.ThemeManager]::Current.ChangeTheme($window, 'Dark.Steel'); $txtThemeLabel.Text = 'Dark Theme' }
    else         { [void][ControlzEx.Theming.ThemeManager]::Current.ChangeTheme($window, 'Light.Blue'); $txtThemeLabel.Text = 'Light Theme' }
    $global:Prefs['DarkMode'] = $isDark
    # The Loaded handler sets IsOn to the stored value; that raises Toggled
    # without a user choice, so nothing is written or reported then.
    $result = if ($script:RestoringTheme) { [pscustomobject]@{ Saved = $true; Message = '' } } else { Save-LauncherSettings -Subject 'Theme choice' }
    Set-ButtonTheme
    Update-TitleBarBrushes
    if (-not $result.Saved) {
        Set-SuiteStatus ($result.Message + ' The theme applies to this session only.')
        [void](Show-ThemedMessage -Owner $window -Title 'Theme Choice Not Saved' -Message $result.Message -Buttons OK -Icon Error)
    }
})

# Suite update: the installed version comes from suite-manifest.json one
# level up (the installer's root); a plain checkout has none and shows no
# banner. The lookup runs off the UI thread and shares the 24-hour cache
# with every tool.
$script:SuiteInstall = Get-SuiteInstallInfo -Path $PSScriptRoot
$script:SuiteUpdate  = $null

function Show-SuiteUpdateBanner {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='Updates in-window controls only.')]
    param($State)
    $script:SuiteUpdate = $State
    if ($State -and $State.Available) {
        $txtUpdate.Text = ('Suite update available: v{0} (installed v{1}). Update closes the launcher and every open tool must be closed first.' -f $State.Latest, $State.Current)
        $pnlUpdate.Visibility = 'Visible'
    }
    else {
        $pnlUpdate.Visibility = 'Collapsed'
    }
}

function Start-SuiteUpdateCheck {
    param([switch]$Force)
    if (-not $script:SuiteInstall.Installed) {
        if ($Force) { Set-SuiteStatus 'Not a suite install: no update check. Install from the suite setup to receive updates.' }
        return
    }
    $state = [hashtable]::Synchronized(@{ Done = $false; Result = $null })
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'MTA'
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript({
        param($State, $ModulePath, $Installed, $ForceCheck)
        try {
            Import-Module $ModulePath -Force -DisableNameChecking
            $State.Result = Get-SuiteUpdateState -InstalledVersion $Installed -Force:$ForceCheck
        }
        catch { $State.Result = [pscustomobject]@{ Current = $Installed; Latest = ''; Available = $false; ReleaseUrl = ''; Checked = $false; Error = $_.Exception.Message } }
        finally { $State.Done = $true }
    }).AddArgument($state).AddArgument((Join-Path $PSScriptRoot 'SuiteCommon\SuiteCommon.psd1')).AddArgument([string]$script:SuiteInstall.Version).AddArgument([bool]$Force)
    $handle = $ps.BeginInvoke()
    if ($Force) { Set-SuiteStatus 'Checking for a suite update...' }
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(400)
    $timer.Add_Tick({
        if (-not $state.Done) { return }
        $timer.Stop()
        try {
            $result = $state.Result
            Show-SuiteUpdateBanner -State $result
            if ($result.Error) { Set-SuiteStatus ('Update check failed: {0}' -f $result.Error) }
            elseif ($result.Available) { Set-SuiteStatus ('Suite update available: v{0}.' -f $result.Latest) }
            elseif ($Force) { Set-SuiteStatus ('The suite is up to date (v{0}).' -f $result.Current) }
        }
        finally {
            try { $ps.EndInvoke($handle) } catch { $null = $_ }
            try { $ps.Dispose() } catch { $null = $_ }
            try { $rs.Close() } catch { $null = $_ }
        }
    }.GetNewClosure())
    $timer.Start()
}

$btnCheckUpdates.Add_Click({ Start-SuiteUpdateCheck -Force })

$btnReleaseNotes.Add_Click({
    $url = ''
    if ($script:SuiteUpdate) { $url = [string]$script:SuiteUpdate.ReleaseUrl }
    if (-not $url) { $url = 'https://github.com/jasonulbright/app-packager-suite/releases/latest' }
    if ($url -match '^https://github\.com/jasonulbright/app-packager-suite/') { try { Start-Process $url } catch { Set-SuiteStatus ('Could not open the release page: ' + $_.Exception.Message) } }
})

$btnUpdateNow.Add_Click({
    if (-not $script:SuiteUpdate -or -not $script:SuiteUpdate.Available) { return }
    $latest = [string]$script:SuiteUpdate.Latest
    $answer = Show-ConfirmDialog -Owner $window -Title 'Update AppPackager Suite' `
        -Message ("Suite v{0} will be downloaded, verified and installed over {1}.`n`nClose every suite tool first. The launcher closes now and reopens when the install finishes. Preferences, window state and logs are kept." -f $latest, $script:SuiteInstall.Root)
    if (-not $answer) { return }
    $btnUpdateNow.IsEnabled = $false
    $window.Cursor = [System.Windows.Input.Cursors]::Wait
    $updateRunspace = $null
    try {
        Set-SuiteStatus ('Downloading SuiteSetup-{0}.exe...' -f $latest)
        # The download and the checks run in a runspace of their own, behind a dialog with Cancel, so that the window keeps
        # its message loop. Cancel stops the download at once and nothing is installed.
        $updateRunspace = New-SuiteBgRunspace -ModulePath (Join-Path $PSScriptRoot 'SuiteCommon\SuiteCommon.psd1')
        $work = Invoke-SuiteUiWork -Owner $window -Runspace $updateRunspace -ReadOnly -Title 'Update AppPackager Suite' `
            -Message ('Downloading SuiteSetup-{0}.exe...' -f $latest) -ArgumentList @($latest) -ScriptBlock {
                param($State, $Version)
                $State['Result'] = Get-SuiteUpdateDownload -Version $Version -CancelState $State
            }
        if ($work.Error) { throw $work.Error }
        if ($work.CancelRequested -or $work.Abandoned -or -not $work.Result) {
            Set-SuiteStatus 'Update cancelled. Nothing was installed.'
            return
        }
        $installer = [string]$work.Result
        Set-SuiteStatus 'Installer verified; closing for the update.'
        $null = Start-SuiteUpdateInstaller -InstallerPath $installer -Relaunch $PSCommandPath
        $window.Close()
    }
    catch {
        Set-SuiteStatus ('Update failed: {0}' -f $_.Exception.Message)
        [void](Show-ThemedMessage -Owner $window -Title 'Update Failed' -Message $_.Exception.Message -Buttons OK -Icon Error)
    }
    finally {
        if ($updateRunspace) {
            try { $updateRunspace.Close() } catch { $null = $_ }
            try { $updateRunspace.Dispose() } catch { $null = $_ }
        }
        $window.Cursor = $null
        $btnUpdateNow.IsEnabled = $true
    }
})

$window.Add_Closing({
    Save-WindowState -Window $window -Path $script:WindowStatePath
})

$window.Add_Loaded({
    Restore-WindowState -Window $window -Path $script:WindowStatePath
    $isDark = [bool]$global:Prefs['DarkMode']
    $script:RestoringTheme = $true
    try { $toggleTheme.IsOn = $isDark } finally { $script:RestoringTheme = $false }
    if (-not $isDark) {
        [void][ControlzEx.Theming.ThemeManager]::Current.ChangeTheme($window, 'Light.Blue')
        $txtThemeLabel.Text = 'Light Theme'
    }
    Set-ButtonTheme
    Update-TitleBarBrushes
    Set-SuiteStatus ('{0} tool(s) found under {1}. Site profile is handed to every launch.' -f $script:Tools.Count, (Get-SuiteToolsRoot))
    Start-SuiteUpdateCheck
})

[void]$window.ShowDialog()
