# Adds a "VDXR Launcher" shortcut to the current user's Start menu (All apps), pointing at the installed build.
# Windows 11 does not let a script pin to Start itself: right-click the entry and choose "Pin to Start".
param([string]$Exe = (Join-Path $PSScriptRoot '..\out\VdxrLauncher.exe'))

$ErrorActionPreference = 'Stop'
$exeFull = (Resolve-Path -LiteralPath $Exe).ProviderPath
$programs = Join-Path ([Environment]::GetFolderPath('Programs')) 'VDXR Launcher.lnk'

$shell = New-Object -ComObject WScript.Shell
$link = $shell.CreateShortcut($programs)
$link.TargetPath = $exeFull
$link.WorkingDirectory = Split-Path $exeFull
$link.Description = 'Start VR games on Virtual Desktop without SteamVR'
$link.IconLocation = "$exeFull,0"
$link.Save()

Write-Output ("Created: {0}" -f $programs)
Write-Output ("Points at: {0}" -f $exeFull)
