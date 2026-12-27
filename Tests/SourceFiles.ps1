# The guard tests read the source files of the work tree. They do not read the run output that the app and the tests leave
# there (Q-305): the Logs, Reports and TestResults folders, the *.local.* files and the saved state and settings of the app.
# Each of these is untracked.

filter Select-SourceFile {
    param([Parameter(Mandatory)][string]$Root)
    $strRelative = $_.FullName.Substring($Root.TrimEnd('\', '/').Length + 1)
    if ($strRelative -notmatch '^(Logs|Reports|TestResults)[\\/]|\.local\.[^\\/]*$|\.(prefs|windowstate)\.json$|^suite\.settings\.json$') { $_ }
}
