# Walks you through the headset tests: SteamVR on its own, then every game through SteamVR (before), then every game through the launcher (after),
# measuring both with compat-test.ps1. Run it yourself in a terminal; it asks you things.
#   powershell -File tools\headset-run.ps1            (the games saved in the launcher, 2 runs each way)
#   powershell -File tools\headset-run.ps1 -List      (only show what would run)
# Stop any time with Ctrl+C. Run it again and it carries on: runs already recorded are skipped.
param([int]$Runs = 2, [string[]]$Only, [switch]$List, [switch]$NoIdle)
$ErrorActionPreference = 'Stop'
$Only = @($Only -split ',' | Where-Object { $_ }) # "powershell -File" hands a,b,c over as one string
$harness = Join-Path $PSScriptRoot 'compat-test.ps1'
$results = Join-Path $PSScriptRoot 'compat-results'

$store = Join-Path $env:APPDATA 'VdxrLauncher\games.json'
if (-not (Test-Path -LiteralPath $store)) { Write-Output 'No games saved. Add them in the launcher first.'; exit 1 }
$saved = Get-Content -LiteralPath $store -Raw | ConvertFrom-Json
$games = @(foreach ($exe in $saved) {
    if (-not (Test-Path -LiteralPath $exe)) { continue }
    $label = if ($exe -match '\\steamapps\\common\\([^\\]+)\\') { $Matches[1] } else { Split-Path -Leaf (Split-Path -Parent $exe) }
    if ($Only -and -not ($Only | Where-Object { $label -like "*$_*" })) { continue }
    [pscustomobject]@{ Label = $label; Exe = $exe }
})
if ($games.Count -eq 0) { Write-Output 'No matching games.'; exit 1 }

# How many runs of this game and side are already recorded.
function Get-Done([string]$label, [string]$mode) {
    @(Get-ChildItem $results -Filter '*.json' -ErrorAction SilentlyContinue | Where-Object Name -ne 'matrix.json' |
        ForEach-Object { Get-Content $_.FullName -Raw | ConvertFrom-Json } |
        Where-Object { $_.label -eq $label -and $_.mode -eq $mode -and $_.status -in 'ran', 'still-running' }).Count
}
function Read-Choice([string]$question) {
    do { $a = (Read-Host "$question [ok / partial / bad]").Trim().ToLower() } until ($a -in 'ok', 'partial', 'bad')
    $a
}

# First, SteamVR by itself: what it costs before any game.
if (-not $NoIdle) {
    Write-Output "`n=== SteamVR alone (no game) ==="
    $done = Get-Done 'SteamVR alone' 'steamvr'
    if ($done -ge $Runs) { Write-Output "$done of $Runs runs already recorded, skipping." }
    elseif ($List) { Write-Output "SteamVR alone: $($Runs - $done) run(s) to do" }
    else {
        for ($n = $done + 1; $n -le $Runs; ) {
            Write-Output "`n--- SteamVR alone, run $n of $Runs ---"
            Write-Output 'Close SteamVR and games. Headset on, connected to Virtual Desktop. Press Enter, wait for the script to say so, then start SteamVR only.'
            $a = Read-Host 'Enter = go, s = skip, q = quit'
            if ($a -eq 'q') { exit 0 }
            if ($a -eq 's') { break }
            & powershell -NoProfile -ExecutionPolicy Bypass -File $harness -Idle -AppearTimeoutSec 300 | Out-Host
            if ((Get-Done 'SteamVR alone' 'steamvr') -ge $n) { $n++ }
        }
    }
}

$sides = @(@{ Mode = 'steamvr'; Name = 'BEFORE: through SteamVR' }, @{ Mode = 'vdxr'; Name = 'AFTER: through the launcher' })
foreach ($side in $sides) {
    Write-Output "`n=== $($side.Name) ==="
    foreach ($g in $games) {
        $done = Get-Done $g.Label $side.Mode
        if ($done -ge $Runs) { Write-Output "$($g.Label): $done of $Runs runs already recorded, skipping."; continue }
        if ($List) { Write-Output "$($g.Label): $($Runs - $done) run(s) to do"; continue }
        for ($n = $done + 1; $n -le $Runs; ) {
            Write-Output "`n--- $($g.Label), run $n of $Runs ---"
            Write-Output 'Close the game and SteamVR. Headset on, connected to Virtual Desktop. Stay in the same spot each run (the main menu).'
            if ($side.Mode -eq 'steamvr') { Write-Output 'After you press Enter: wait for the script to say so, then start SteamVR and the game yourself.' }
            else { Write-Output 'After you press Enter the launcher starts the game. Do not start SteamVR.' }
            $a = Read-Host 'Enter = go, s = skip this game, q = quit'
            if ($a -eq 'q') { exit 0 }
            if ($a -eq 's') { break }
            & powershell -NoProfile -ExecutionPolicy Bypass -File $harness -Exe $g.Exe -Label $g.Label -Mode $side.Mode -Condition 'main menu' -AppearTimeoutSec 300 | Out-Host
            if ((Get-Done $g.Label $side.Mode) -lt $n) { Write-Output 'That run was not recorded as working (read the message above). You can try it again or skip.'; continue }
            if ($side.Mode -eq 'steamvr') { $n++; continue } # SteamVR's own tracking and bindings are not what is being tested
            $t = Read-Choice 'Picture, head tracking and floor height'
            $b = Read-Choice 'Controllers and buttons'
            $notes = Read-Host 'Anything odd? (Enter for none)'
            $amend = @('-Amend', 'latest', '-Tracking', $t, '-Bindings', $b)
            if ($notes) { $amend += @('-Notes', $notes) }
            & powershell -NoProfile -ExecutionPolicy Bypass -File $harness @amend | Out-Host
            $n++
        }
    }
}
if (-not $List) { & powershell -NoProfile -ExecutionPolicy Bypass -File $harness -Report | Out-Host }
