# Compatibility test harness: runs one game through the launcher (or records a SteamVR run) and writes one JSON record.
#
#   Run:     powershell -File tools\compat-test.ps1 -Exe "<game exe>" -Label "Google Earth VR" [-Mode vdxr|steamvr] [-Condition "main menu, seated"]
#   Amend:   powershell -File tools\compat-test.ps1 -Amend latest -Tracking ok -Bindings ok -Notes "..."     (what only a person in the headset can judge)
#   Report:  powershell -File tools\compat-test.ps1 -Report                                                  (Markdown matrix, also written to compat-results\matrix.md)
#   Check:   add -DryRun to a run to only read: anti-cheat markers, architecture and the route the launcher would take. Nothing is launched.
#
# Same conditions, so the numbers can be compared (the report refuses to compare runs that differ):
#   - Close SteamVR, other VR apps and anything heavy on the GPU first. The baseline is taken before anything starts and must be quiet.
#   - Use the same scene for every run of a game (-Condition), the same -SampleDelaySec, the same driver. Run each side (vdxr, steamvr) at least twice.
#   - vdxr mode starts the game through the launcher. steamvr mode starts nothing: take the baseline, then start SteamVR and the game by hand.
#   - Headline numbers (VRAM, RAM, CPU, GPU 3D) count only the game plus the VR runtime processes (SteamVR's, or Virtual Desktop's), so a
#     browser or wallpaper app changing in the background cannot move them. The system-wide change is kept in each record as a cross-check;
#     the report notes runs where the two disagree a lot. Memory the driver holds for them outside those processes is not counted.
#   - The same measurements are taken after the same SampleDelaySec for both sides. A saving is only reported as a result with 2+ runs per side.
#
# Games with anti-cheat markers are skipped before anything else touches their folder. The game is never killed; -AutoClose only asks its window to close.
# Results hold local paths and logs: compat-results\ is git-ignored, do not publish its raw files.
[CmdletBinding()]
param(
    [string]$Exe, [string]$Label, [ValidateSet('vdxr', 'steamvr')][string]$Mode = 'vdxr',
    [string]$GameArgs = '', [string]$Condition = '', [switch]$DryRun, [switch]$AutoClose, [switch]$Force, [switch]$Idle,
    [int]$SampleDelaySec = 60, [int]$SampleCount = 3, [int]$SampleGapSec = 5,
    [int]$AppearTimeoutSec = 120, [int]$MaxPlaySec = 900,
    [string]$Amend, [ValidateSet('ok', 'partial', 'bad', 'na', 'unknown')][string]$Tracking, [ValidateSet('ok', 'partial', 'bad', 'na', 'unknown')][string]$Bindings, [string]$Notes,
    [switch]$Report,
    [string]$Launcher, [string]$ResultsDir
)
$ErrorActionPreference = 'Stop'
# Defaults are set here: Windows PowerShell 5.1 leaves $PSScriptRoot empty inside a parameter default.
if (-not $Launcher) { $Launcher = Join-Path $PSScriptRoot '..\out\VdxrLauncher.exe' }
if (-not $ResultsDir) { $ResultsDir = Join-Path $PSScriptRoot 'compat-results' }
$null = New-Item -ItemType Directory -Path $ResultsDir -Force

function Save-Json($obj, $path) { [IO.File]::WriteAllText($path, ($obj | ConvertTo-Json -Depth 8), (New-Object Text.UTF8Encoding($false))) }
function Get-Median($v) { $s = @($v | Where-Object { $null -ne $_ } | Sort-Object); if ($s.Count -eq 0) { return $null }; $m = [int][math]::Floor($s.Count / 2); if ($s.Count % 2) { $s[$m] } else { ($s[$m - 1] + $s[$m]) / 2 } }

# ---------- amend ----------
if ($Amend) {
    $files = @(Get-ChildItem $ResultsDir -Filter '*.json' | Where-Object Name -ne 'matrix.json' | Sort-Object LastWriteTime)
    $hit = if ($Amend -eq 'latest') { @($files | Select-Object -Last 1) } else { @($files | Where-Object { $_.BaseName -like "*$Amend*" }) }
    if ($hit.Count -ne 1) { Write-Output "Amend: expected one record for '$Amend', found $($hit.Count)."; exit 2 }
    $rec = Get-Content $hit[0].FullName -Raw | ConvertFrom-Json
    if ($Tracking) { $rec.tracking = $Tracking }
    if ($Bindings) { $rec.bindings = $Bindings }
    if ($Notes) { $rec.notes = $Notes }
    Save-Json $rec $hit[0].FullName
    Write-Output "Updated $($hit[0].Name): tracking=$($rec.tracking) bindings=$($rec.bindings)"
    exit 0
}

# ---------- report ----------
if ($Report) {
    $recs = @(Get-ChildItem $ResultsDir -Filter '*.json' | Where-Object Name -ne 'matrix.json' | ForEach-Object { Get-Content $_.FullName -Raw | ConvertFrom-Json } | Where-Object { $_.status -ne 'dry-run' })
    $rows = foreach ($g in ($recs | Group-Object label | Sort-Object Name)) {
        $all = @($g.Group | Sort-Object started)
        $last = $all[-1]
        if ($last.status -eq 'skipped-anticheat') {
            [pscustomobject]@{ Game = $g.Name; Arch = 'not read'; Route = 'none'; AntiCheat = 'detected - skipped'; Launch = 'skipped'; Tracking = 'n/a'; Bindings = 'n/a'; Restore = 'n/a (untouched)'; Vram = '-'; Ram = '-'; Cpu = '-'; Gpu = '-'; Runs = '0'; Notes = ($last.antiCheatMarkers -join ', ') }
            continue
        }
        $v = @($all | Where-Object { $_.mode -eq 'vdxr' -and $_.status -ne 'skipped-anticheat' })
        $s = @($all | Where-Object { $_.mode -eq 'steamvr' })
        $vref = if ($v.Count) { $v[-1] } else { $last }
        $ran = @($v | Where-Object { $_.status -in 'ran', 'still-running' }).Count
        $launch = if ($v.Count) { "ran $ran/$($v.Count)" } else { 'no vdxr run' }
        if ($v.Count -and ($v | Where-Object { $_.status -eq 'exited-early' })) { $launch += ' (exited early: ' + (($v | Where-Object { $_.status -eq 'exited-early' } | ForEach-Object { "$($_.lifetimeSec)s" }) -join ', ') + ')' }
        # dllRestored is true, false or text ('n/a', 'not checked'); compare as text, a bool against 'n/a' coerces the wrong way.
        $rest = @($v | Where-Object { "$($_.dllRestored)" -in 'True', 'False' })
        $restore = if ($rest | Where-Object { "$($_.dllRestored)" -eq 'False' }) { 'FAILED' } elseif ($rest.Count) { 'ok' } elseif ($v.Count) { 'n/a (no swap)' } else { '-' }
        $am = @($v | Where-Object { $_.tracking -ne 'unknown' } | Select-Object -Last 1)
        $vv = @($v | Where-Object { $null -ne $_.vram -and $null -ne $_.vram.adapterDeltaMB })
        $sv = @($s | Where-Object { $null -ne $_.vram -and $null -ne $_.vram.adapterDeltaMB })
        $note = @()
        if ($vref.arch -eq 32) { $note += 'EXPERIMENTAL 32-bit' }
        if ($vref.routeVerified -eq $false) { $note += 'route mismatch (planned ' + $vref.route + ')' }
        $bases = @($vv + $sv | ForEach-Object { $_.vram.baselineAdapterMB })
        $fp = @($vv + $sv | ForEach-Object { $_.env.gpu + '|' + $_.env.driver } | Select-Object -Unique)
        if ($bases.Count -gt 1 -and (($bases | Measure-Object -Maximum).Maximum - ($bases | Measure-Object -Minimum).Minimum) -gt 300) { $note += 'baselines differ >300 MB: redo' }
        if ($fp.Count -gt 1) { $note += 'GPU/driver changed: not comparable' }
        if ($vv.Count -eq 1 -or $sv.Count -eq 1) { $note += 'single run on a side: redo' }
        $conds = @($vv + $sv | ForEach-Object { $_.condition } | Select-Object -Unique)
        if ($conds.Count -gt 1) { $note += 'different scenes' }
        $comparable = ($vv.Count -ge 2 -and $sv.Count -ge 2 -and $fp.Count -le 1 -and $conds.Count -le 1)
        # "VDXR vs SteamVR (saved N)": median over each side's runs. The saving is only stated as a result when the two sides are comparable.
        function Pair([scriptblock]$get, [string]$unit) {
            $a = Get-Median ($vv | ForEach-Object { & $get $_ }); $b = Get-Median ($sv | ForEach-Object { & $get $_ })
            if ($null -eq $a -and $null -eq $b) { return '-' }
            $fa = if ($null -ne $a) { '{0:N0}' -f $a } else { '-' }; $fb = if ($null -ne $b) { '{0:N0}' -f $b } else { '-' }
            $d = if ($null -ne $a -and $null -ne $b) { ' (saved {0:N0}{1})' -f ($b - $a), $(if ($comparable) { '' } else { ', not comparable' }) } else { '' }
            "$fa vs $fb$d"
        }
        $cVram = Pair { param($r) $r.vram.groupsMB } 'MB'
        $cRam = Pair { param($r) $r.ram.groupsMB } 'MB'
        # The system-wide figures are only a cross-check: when they disagree a lot, other apps moved memory during that run.
        $drift = @($vv + $sv | Where-Object { [math]::Abs($_.vram.adapterDeltaMB - $_.vram.groupsMB) -gt 300 -or [math]::Abs($_.ram.deltaMB - $_.ram.groupsMB) -gt 1000 }).Count
        if ($drift) { $note += "other apps moved system memory in $drift run(s); headline ignores that" }
        $cCpu = Pair { param($r) $r.cpu.vrAndGamePct } '%'
        $cGpu = Pair { param($r) $r.gpuUtil.vrAndGamePct } '%'
        [pscustomobject]@{
            Game = $g.Name; Arch = "$($vref.arch)-bit"; Route = $vref.route
            AntiCheat = $(if ($vref.antiCheatMarkers.Count) { 'detected' } else { 'none found' })
            Launch = $launch; Tracking = $(if ($am.Count) { $am[0].tracking } else { 'unknown' }); Bindings = $(if ($am.Count) { $am[0].bindings } else { 'unknown' })
            Restore = $restore
            Vram = $cVram; Ram = $cRam; Cpu = $cCpu; Gpu = $cGpu
            Runs = "$($v.Count) vdxr / $($s.Count) steamvr"; Notes = ($note -join '; ')
        }
    }
    $md = @('| Game | Arch | Route | Anti-cheat | Launch | Tracking | Bindings | DLL restore | VRAM MB (VDXR vs SteamVR) | RAM MB | CPU % | GPU 3D % | Runs | Notes |', '|---|---|---|---|---|---|---|---|---|---|---|---|---|---|')
    foreach ($r in $rows) { $md += "| $($r.Game) | $($r.Arch) | $($r.Route) | $($r.AntiCheat) | $($r.Launch) | $($r.Tracking) | $($r.Bindings) | $($r.Restore) | $($r.Vram) | $($r.Ram) | $($r.Cpu) | $($r.Gpu) | $($r.Runs) | $($r.Notes) |" }
    $md += ''
    $md += 'Each cell is VDXR vs SteamVR, median over the runs of each side, for the game plus the VR runtime processes (SteamVR, or Virtual Desktop).'
    $md += 'VRAM = dedicated GPU memory of those processes. RAM = their working set. CPU = % of all cores they use. GPU 3D = their 3D engine use, % of the GPU. (System-wide changes are in the raw records as a cross-check.)'
    $md += 'Saved = SteamVR minus VDXR. It is only a result when each side has 2+ runs, the same scene, and the same GPU and driver.'
    [IO.File]::WriteAllText((Join-Path $ResultsDir 'matrix.md'), ($md -join "`r`n"), (New-Object Text.UTF8Encoding($false)))
    Save-Json @($rows) (Join-Path $ResultsDir 'matrix.json')
    $md
    exit 0
}

# ---------- run ----------
# -Idle measures SteamVR by itself, with no game: the same baseline and samples, so it compares with the game runs.
if ($Idle) { $Mode = 'steamvr'; if (-not $Label) { $Label = 'SteamVR alone' }; $gameDir = 'Z:\no-game-in-an-idle-run' }
else {
    if (-not $Exe -or -not $Label) { Write-Output 'Usage: -Exe <game exe> -Label <name>   (or -Idle, -Amend, or -Report). See the header of this script.'; exit 2 }
    if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) { Write-Output "Game exe not found: $Exe"; exit 2 }
    $Exe = (Resolve-Path -LiteralPath $Exe).ProviderPath
    # The game's folder, as the launcher sees it (GameDir in Program.cs): the Steam game folder when under steamapps\common, else the exe's folder.
    $sm = [regex]::Match($Exe, '^(?<root>.*\\steamapps\\common\\[^\\]+)\\', 'IgnoreCase')
    $gameDir = if ($sm.Success) { $sm.Groups['root'].Value } else { Split-Path $Exe }
}
$started = Get-Date
$runId = '{0}-{1}-{2}' -f $started.ToString('yyyyMMdd-HHmmss'), ($Label -replace '[^A-Za-z0-9]+', '-').Trim('-'), $Mode
$recPath = Join-Path $ResultsDir "$runId.json"
$rec = [ordered]@{ runId = $runId; label = $Label; mode = $Mode; started = $started.ToString('s'); condition = $Condition; status = 'new'; tracking = 'unknown'; bindings = 'unknown'; notes = '' }

# Walk a folder without following junctions or links, like the launcher does.
function Get-Tree([string]$root, [int]$maxDepth = 12) {
    $out = New-Object 'System.Collections.Generic.List[IO.FileSystemInfo]'
    function Step($d, $depth) {
        try { $items = $d.GetFileSystemInfos() } catch { return }
        foreach ($i in $items) {
            if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            $out.Add($i)
            if (($i -is [IO.DirectoryInfo]) -and $depth -lt $maxDepth) { Step $i ($depth + 1) }
        }
    }
    Step (New-Object IO.DirectoryInfo $root) 1
    $out
}

if (-not $Idle) {
# 1. Anti-cheat first. The pattern is read from Program.cs so the launcher and this script cannot disagree.
$src = Get-Content (Join-Path $PSScriptRoot '..\Program.cs') -Raw
$m = [regex]::Match($src, 'var antiCheat = new Regex\(@"([^"]+)"')
if (-not $m.Success) { Write-Output 'Could not read the anti-cheat pattern from Program.cs.'; exit 3 }
$ac = New-Object Text.RegularExpressions.Regex($m.Groups[1].Value, 'IgnoreCase')
$markers = @(Get-Tree $gameDir | Where-Object { $ac.IsMatch($_.Name) } | ForEach-Object { $_.Name } | Select-Object -Unique -First 10)
$rec.antiCheatMarkers = $markers
if ($markers.Count) {
    $rec.status = 'skipped-anticheat'
    Save-Json $rec $recPath
    Write-Output "SKIPPED: anti-cheat markers found ($($markers -join ', ')). Nothing was read, changed or launched. Record: $runId"
    exit 0
}

# 2. Architecture from the PE header, route from the launcher's own decisions.
function Get-Machine([string]$path) {
    try { $fs = [IO.File]::OpenRead($path); $br = New-Object IO.BinaryReader $fs; $fs.Position = 0x3C; $fs.Position = $br.ReadInt32() + 4; $br.ReadUInt16() } catch { 0 } finally { if ($br) { $br.Dispose() } }
}
$mach = Get-Machine $Exe
$rec.arch = switch ($mach) { 0x8664 { 64 } 0x14C { 32 } default { 0 } }
function Invoke-Cli([string[]]$a, [switch]$Background) {
    $o = [IO.Path]::GetTempFileName(); $e = [IO.Path]::GetTempFileName()
    $p = Start-Process $Launcher -ArgumentList $a -RedirectStandardOutput $o -RedirectStandardError $e -WindowStyle Hidden -PassThru
    if ($Background) { return [pscustomobject]@{ Proc = $p; Out = $o; Err = $e } }
    $p.WaitForExit(); [pscustomobject]@{ Exit = $p.ExitCode; Out = (Get-Content $o -Raw -ea 0); Err = (Get-Content $e -Raw -ea 0) }
}
if (-not (Test-Path -LiteralPath $Launcher)) { Write-Output "Launcher not found: $Launcher"; exit 2 }
$q = '"' + $Exe + '"'
$native = ((Invoke-Cli @('--oculus-native', $q)).Out -as [string]).Trim() -eq 'True'
$needsOc = ((Invoke-Cli @('--needs-oc', $q)).Out -as [string]).Trim() -eq 'True'
$rec.route = if ($Mode -eq 'steamvr') { 'steamvr' } elseif ($native) { 'oculus-native' } elseif ($needsOc) { 'opencomposite' } else { 'xr-runtime-json' }

# 3. DLL state before (only openvr_api.dll is ever changed by the launcher).
function Get-DllState { Get-Tree $gameDir | Where-Object { $_.Name -ieq 'openvr_api.dll' } | ForEach-Object { [pscustomobject]@{ path = $_.FullName.Substring($gameDir.Length); sha = (Get-FileHash $_.FullName -Algorithm SHA256).Hash } } }
function Get-Leftovers { @(Get-Tree $gameDir | Where-Object { $_.Name -like '*.vdxr-bak' -or $_.Name -like '*.vdxr-tmp' } | ForEach-Object { $_.Name }) }
$dllBefore = @(Get-DllState)
$rec.dllBefore = $dllBefore
}

# Fingerprint: runs that differ here are not comparable.
$gpu = Get-CimInstance Win32_VideoController | Where-Object { $_.Name -notmatch 'Virtual|StarDesk|Basic' } | Select-Object -First 1
$vram = $null; try { $vram = [int]((& nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>$null) | Select-Object -First 1) } catch { }
$streamer = 'C:\Program Files\Virtual Desktop Streamer\VirtualDesktop.Streamer.exe'
$rec.env = [ordered]@{
    gpu = $gpu.Name; driver = $gpu.DriverVersion; vramTotalMB = $vram; windows = [Environment]::OSVersion.Version.ToString()
    launcher = $(if (-not $Idle -and (Test-Path $Launcher)) { (Get-FileHash $Launcher -Algorithm SHA256).Hash.Substring(0, 12) })
    virtualDesktop = $(if (Test-Path $streamer) { (Get-Item $streamer).VersionInfo.FileVersion })
}
if ($DryRun -and -not $Idle) {
    $rec.status = 'dry-run'; Save-Json $rec $recPath
    Write-Output ("DRY RUN {0}: {1}-bit, route {2}, anti-cheat markers: none, openvr_api.dll files: {3}. Nothing launched. Record: {4}" -f $Label, $rec.arch, $rec.route, $dllBefore.Count, $runId)
    exit 0
}
if (-not $Idle -and $rec.arch -eq 0) { $rec.status = 'not-a-pe'; Save-Json $rec $recPath; Write-Output 'Not a Windows program (no PE header).'; exit 2 }

# 4. GPU memory helpers.
$vrStack = '^(vrserver|vrcompositor|vrmonitor|vrdashboard|vrwebhelper|vrstartup)$'
function Get-GameProcs { $pre = $gameDir.TrimEnd('\') + '\'; @(Get-Process | Where-Object { $_.Path -and $_.Path.StartsWith($pre, 'OrdinalIgnoreCase') -and $_.Name -notmatch 'crash|unins|setup|redist|install|report|helper|updater' }) }
function Get-GpuSnapshot {
    $ad = (Get-Counter '\GPU Adapter Memory(*)\Dedicated Usage' -ErrorAction SilentlyContinue).CounterSamples | Sort-Object CookedValue -Descending | Select-Object -First 1
    $luid = [regex]::Match($ad.InstanceName, 'luid_0x[0-9a-fA-F]+_0x[0-9a-fA-F]+').Value
    $per = @{}
    foreach ($s in (Get-Counter '\GPU Process Memory(*)\Dedicated Usage' -ErrorAction SilentlyContinue).CounterSamples) {
        if ($s.InstanceName -notlike "*$luid*") { continue }
        $pm = [regex]::Match($s.InstanceName, 'pid_(\d+)_'); if (-not $pm.Success) { continue }
        $id = [int]$pm.Groups[1].Value; $per[$id] = [double]$per[$id] + $s.CookedValue
    }
    [pscustomobject]@{ AdapterMB = [math]::Round($ad.CookedValue / 1MB, 1); PerPid = $per; Luid = $luid }
}
# Which group a process belongs to: the game itself, SteamVR's processes, or Virtual Desktop's. Everything else is noise.
function Get-Groups {
    $gp = @((Get-GameProcs).Id); $map = @{}
    foreach ($p in Get-Process) { if ($gp -contains $p.Id) { $map[$p.Id] = 'game' } elseif ($p.Name -match $vrStack) { $map[$p.Id] = 'steamvr' } elseif ($p.Name -like 'VirtualDesktop.*') { $map[$p.Id] = 'vd' } }
    $map
}
function Get-CpuSeconds($groups) { $t = @{}; foreach ($id in $groups.Keys) { try { $t[$id] = (Get-Process -Id $id -ea Stop).TotalProcessorTime.TotalSeconds } catch { } }; $t }
# 3D engine use per process on the busiest adapter (what a game and a VR compositor draw with), as % of the GPU.
function Get-GpuEngine3D($luid) {
    $per = @{}
    foreach ($s in (Get-Counter '\GPU Engine(*)\Utilization Percentage' -ErrorAction SilentlyContinue).CounterSamples) {
        if ($s.InstanceName -notlike "*$luid*" -or $s.InstanceName -notlike '*engtype_3D*') { continue }
        $pm = [regex]::Match($s.InstanceName, 'pid_(\d+)_'); if (-not $pm.Success) { continue }
        $per[[int]$pm.Groups[1].Value] = [double]$per[[int]$pm.Groups[1].Value] + $s.CookedValue
    }
    $per
}
function Add-Group($map, $perPid, $scale) { $sum = @{ game = 0.0; steamvr = 0.0; vd = 0.0 }; foreach ($k in $perPid.Keys) { if ($map.ContainsKey($k)) { $sum[$map[$k]] += $perPid[$k] / $scale } }; $sum }
# Takes $n samples $gap seconds apart. CPU use is measured over the whole window from processor-time counters.
function Get-Sample([int]$n, [int]$gap) {
    $map0 = Get-Groups; $c0 = Get-CpuSeconds $map0; $w0 = Get-Date
    $items = @(1..$n | ForEach-Object {
        if ($_ -gt 1) { Start-Sleep $gap }
        $map = Get-Groups; $snap = Get-GpuSnapshot
        $luid = $snap.Luid
        $mem = Add-Group $map $snap.PerPid 1MB
        $eng = Add-Group $map (Get-GpuEngine3D $luid) 1
        $os = Get-CimInstance Win32_OperatingSystem
        $ws = @{ game = 0.0; steamvr = 0.0; vd = 0.0 }; $pv = @{ game = 0.0; steamvr = 0.0; vd = 0.0 }
        foreach ($p in Get-Process) { if ($map.ContainsKey($p.Id)) { $ws[$map[$p.Id]] += $p.WorkingSet64 / 1MB; $pv[$map[$p.Id]] += $p.PrivateMemorySize64 / 1MB } }
        [pscustomobject]@{
            adapter = $snap.AdapterMB; game = [math]::Round($mem.game, 1); steamvr = [math]::Round($mem.steamvr, 1); vd = [math]::Round($mem.vd, 1); top = $snap.PerPid
            ramUsedMB = [math]::Round(($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / 1KB, 0)
            wsGame = [math]::Round($ws.game); wsSteamvr = [math]::Round($ws.steamvr); wsVd = [math]::Round($ws.vd)
            privGame = [math]::Round($pv.game); privSteamvr = [math]::Round($pv.steamvr); privVd = [math]::Round($pv.vd)
            gpu3dGame = [math]::Round($eng.game, 1); gpu3dSteamvr = [math]::Round($eng.steamvr, 1); gpu3dVd = [math]::Round($eng.vd, 1)
        } })
    $w1 = Get-Date; $map1 = Get-Groups; $c1 = Get-CpuSeconds $map1
    $secs = [math]::Max(0.5, ($w1 - $w0).TotalSeconds); $cores = [Environment]::ProcessorCount
    $cpu = @{ game = 0.0; steamvr = 0.0; vd = 0.0 }
    foreach ($id in $c0.Keys) { if ($c1.ContainsKey($id) -and $map1.ContainsKey($id)) { $cpu[$map1[$id]] += ($c1[$id] - $c0[$id]) / $secs / $cores * 100 } }
    [pscustomobject]@{ items = $items; cpu = $cpu; cpuWindowSec = [math]::Round($secs, 1); cores = $cores }
}

# 5. Quiet baseline: no SteamVR processes, no game. Disturbed baselines are recorded and the run is marked.
$disturbed = @()
if (Get-Process | Where-Object { $_.Name -match $vrStack }) { $disturbed += 'SteamVR was running at baseline' }
if ((Get-GameProcs).Count) { $disturbed += 'the game was already running' }
if ($disturbed.Count -and -not $Force) { Write-Output ("Not quiet: {0}. Close it and run again (or -Force to record anyway)." -f ($disturbed -join ', ')); exit 4 }
$baseRun = Get-Sample 3 2
$base = $baseRun.items
$baseTop = $base[-1].top.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 5 | ForEach-Object { '{0} {1} MB' -f (Get-Process -Id $_.Key -ea 0).Name, [math]::Round($_.Value / 1MB) }
$baselineMB = Get-Median ($base | ForEach-Object { $_.adapter })
$baselineRamMB = Get-Median ($base | ForEach-Object { $_.ramUsedMB })
Write-Output ("Baseline: adapter memory {0} MB, system RAM in use {1} MB. Heaviest GPU users: {2}" -f $baselineMB, $baselineRamMB, ($baseTop -join '; '))

if ($Idle) {
    Write-Output "Now start SteamVR by hand, no game. Waiting up to $AppearTimeoutSec s for it..."
    $t0 = Get-Date
    while (-not (Get-Process vrcompositor -ea 0) -and ((Get-Date) - $t0).TotalSeconds -lt $AppearTimeoutSec) { Start-Sleep -Milliseconds 500 }
    if (-not (Get-Process vrcompositor -ea 0)) { Write-Output 'SteamVR did not start in time. Nothing recorded.'; exit 5 }
    Write-Output "SteamVR is up. Leave it alone; measuring in $SampleDelaySec s..."
    Start-Sleep -Seconds $SampleDelaySec
    $sr = Get-Sample $SampleCount $SampleGapSec; $s = $sr.items
    if (-not (Get-Process vrcompositor -ea 0)) { Write-Output 'SteamVR closed while measuring. Nothing recorded.'; exit 5 }
    function Med($f) { Get-Median ($s | ForEach-Object { $_.$f }) }
    $rec.arch = 64; $rec.route = 'steamvr'; $rec.status = 'ran'; $rec.tracking = 'na'; $rec.bindings = 'na'; $rec.dllRestored = 'n/a'; $rec.routeVerified = $true
    $rec.ram = [ordered]@{ baselineUsedMB = $baselineRamMB; usedMB = Med 'ramUsedMB'; deltaMB = [math]::Round((Med 'ramUsedMB') - $baselineRamMB, 0); groupsMB = [math]::Round((Med 'wsSteamvr') + (Med 'wsVd'), 0); workingSetMB = [ordered]@{ steamvr = Med 'wsSteamvr'; virtualDesktop = Med 'wsVd' } }
    $rec.cpu = [ordered]@{ steamvrPct = [math]::Round($sr.cpu.steamvr, 1); virtualDesktopPct = [math]::Round($sr.cpu.vd, 1); vrAndGamePct = [math]::Round($sr.cpu.steamvr + $sr.cpu.vd, 1); windowSec = $sr.cpuWindowSec; cores = $sr.cores }
    $rec.gpuUtil = [ordered]@{ steamvrPct = Med 'gpu3dSteamvr'; virtualDesktopPct = Med 'gpu3dVd'; vrAndGamePct = [math]::Round((Med 'gpu3dSteamvr') + (Med 'gpu3dVd'), 1) }
    $rec.vram = [ordered]@{ baselineAdapterMB = $baselineMB; baselineHeaviest = $baseTop; sampleAdapterMB = Get-Median ($s | ForEach-Object { $_.adapter }); adapterDeltaMB = [math]::Round((Get-Median ($s | ForEach-Object { $_.adapter })) - $baselineMB, 1); steamvrMB = Med 'steamvr'; virtualDesktopMB = Med 'vd'; groupsMB = [math]::Round((Med 'steamvr') + (Med 'vd'), 1); samples = $SampleCount; sampleDelaySec = $SampleDelaySec }
    Save-Json $rec $recPath
    Write-Output ("SteamVR alone: GPU memory +{0} MB total ({1} MB in SteamVR processes), RAM +{2} MB ({3} MB in SteamVR processes). Record: {4}" -f $rec.vram.adapterDeltaMB, (Med 'steamvr'), $rec.ram.deltaMB, (Med 'wsSteamvr'), $runId)
    exit 0
}

# 6. Launch (vdxr) or wait for a hand start (steamvr).
$launcherRun = $null
if ($Mode -eq 'vdxr') {
    $cli = @('--launch', '--wait', $q); if ($GameArgs) { $cli += $GameArgs }
    $launcherRun = Invoke-Cli $cli -Background
} else { Write-Output "Now start SteamVR, then the game, by hand. Waiting up to $AppearTimeoutSec s for the game..." }
$t0 = Get-Date
$game = @()
while (-not $game.Count -and ((Get-Date) - $t0).TotalSeconds -lt $AppearTimeoutSec) { Start-Sleep -Milliseconds 500; $game = Get-GameProcs }
$sampled = $false; $rec.status = 'not-started'
if ($game.Count) {
    $appeared = Get-Date; $rec.timeToStartSec = [math]::Round(($appeared - $t0).TotalSeconds, 1); $rec.status = 'ran'
    $first = $game
    # Wait for the sample moment; if the game is gone first, it exited early.
    while (((Get-Date) - $appeared).TotalSeconds -lt $SampleDelaySec) {
        Start-Sleep -Milliseconds 500
        if (-not (Get-GameProcs).Count) { $rec.status = 'exited-early'; $rec.lifetimeSec = [math]::Round(((Get-Date) - $appeared).TotalSeconds, 1); break }
    }
    if ($rec.status -eq 'ran') {
        $sr = Get-Sample $SampleCount $SampleGapSec
        $s = $sr.items
        if (-not (Get-GameProcs).Count) { $rec.status = 'closed-while-measuring' } # not a valid run
        function Med($f) { Get-Median ($s | ForEach-Object { $_.$f }) }
        # RAM: system RAM in use minus the quiet baseline is the headline; working set and private bytes split it by group.
        $rec.ram = [ordered]@{
            baselineUsedMB = $baselineRamMB; usedMB = Med 'ramUsedMB'; deltaMB = [math]::Round((Med 'ramUsedMB') - $baselineRamMB, 0)
            groupsMB = [math]::Round((Med 'wsGame') + (Med 'wsSteamvr') + (Med 'wsVd'), 0) # the headline: working set of game + VR runtime processes
            workingSetMB = [ordered]@{ game = Med 'wsGame'; steamvr = Med 'wsSteamvr'; virtualDesktop = Med 'wsVd' }
            privateMB = [ordered]@{ game = Med 'privGame'; steamvr = Med 'privSteamvr'; virtualDesktop = Med 'privVd' }
        }
        # CPU: % of the whole CPU (all cores) used by each group over the sample window.
        $rec.cpu = [ordered]@{
            gamePct = [math]::Round($sr.cpu.game, 1); steamvrPct = [math]::Round($sr.cpu.steamvr, 1); virtualDesktopPct = [math]::Round($sr.cpu.vd, 1)
            vrAndGamePct = [math]::Round($sr.cpu.game + $sr.cpu.steamvr + $sr.cpu.vd, 1); windowSec = $sr.cpuWindowSec; cores = $sr.cores
        }
        # GPU: 3D engine use as % of the GPU, per group.
        $rec.gpuUtil = [ordered]@{
            gamePct = Med 'gpu3dGame'; steamvrPct = Med 'gpu3dSteamvr'; virtualDesktopPct = Med 'gpu3dVd'
            vrAndGamePct = [math]::Round((Med 'gpu3dGame') + (Med 'gpu3dSteamvr') + (Med 'gpu3dVd'), 1)
        }
        $rec.vram = [ordered]@{
            baselineAdapterMB = $baselineMB; baselineHeaviest = $baseTop
            sampleAdapterMB = Get-Median ($s | ForEach-Object { $_.adapter })
            adapterDeltaMB = [math]::Round((Get-Median ($s | ForEach-Object { $_.adapter })) - $baselineMB, 1)
            gameMB = Med 'game'; steamvrMB = Med 'steamvr'; virtualDesktopMB = Med 'vd'
            groupsMB = [math]::Round((Med 'game') + (Med 'steamvr') + (Med 'vd'), 1) # the headline: game + VR runtime processes only, immune to other apps
            samples = $SampleCount; sampleDelaySec = $SampleDelaySec
        }
        # What actually loaded, to check the route the launcher chose.
        $mods = @(); foreach ($gp in (Get-GameProcs)) { try { $mods += @($gp.Modules) } catch { } }
        $bundled = @('openvr_api.dll', 'openvr_api32.dll') | ForEach-Object { Join-Path (Split-Path $Launcher) "opencomposite\$_" } | Where-Object { Test-Path $_ } | ForEach-Object { (Get-FileHash $_ -Algorithm SHA256).Hash }
        $ocLoaded = [bool]($mods | Where-Object { $_.ModuleName -ieq 'openvr_api.dll' -and ($bundled -contains (Get-FileHash $_.FileName -Algorithm SHA256).Hash) })
        $rec.observed = [ordered]@{ injectorLoaded = [bool]($mods | Where-Object ModuleName -eq 'VirtualDesktop.Injector64.dll'); openCompositeLoaded = $ocLoaded; steamvrRunning = [bool](Get-Process | Where-Object { $_.Name -match $vrStack }); modulesReadable = ($mods.Count -gt 0) }
        $rec.routeVerified = if (-not $rec.observed.modulesReadable) { 'unknown' } elseif ($Mode -eq 'steamvr') { $rec.observed.steamvrRunning } else {
            switch ($rec.route) { 'oculus-native' { $rec.observed.injectorLoaded -and -not $rec.observed.steamvrRunning } 'opencomposite' { $ocLoaded -and -not $rec.observed.steamvrRunning } default { -not $ocLoaded -and -not $rec.observed.injectorLoaded -and -not $rec.observed.steamvrRunning } }
        }
        $sampled = $true
    }
    # The person closes the game (or -AutoClose asks its window to close). Nothing is killed.
    if ($AutoClose) { foreach ($gp in (Get-GameProcs)) { $null = $gp.CloseMainWindow() } }
    $deadline = (Get-Date).AddSeconds($(if ($AutoClose) { 60 } else { $MaxPlaySec }))
    while ((Get-GameProcs).Count -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 1 }
    if ((Get-GameProcs).Count) { $rec.status = 'still-running' }
}

# 7. Clean exit and restore: the launcher waits 30 s after the game closes, then puts the DLL back.
if ($launcherRun -and $rec.status -ne 'still-running') { $null = $launcherRun.Proc.WaitForExit(180000); $rec.launcherExited = $launcherRun.Proc.HasExited }
if ($rec.status -ne 'still-running') {
    $after = @(Get-DllState); $left = Get-Leftovers
    $same = ($after.Count -eq $dllBefore.Count) -and -not (Compare-Object @($after | ForEach-Object { $_.path + $_.sha }) @($dllBefore | ForEach-Object { $_.path + $_.sha }))
    $rec.dllRestored = if (-not $dllBefore.Count) { 'n/a' } else { [bool]($same -and -not $left.Count) }
    $rec.leftovers = $left
} else { $rec.dllRestored = 'not checked: game still running' }

# 8. 32-bit titles: keep init errors and missing-runtime logs apart, marked experimental. Nothing here changes the launch.
if ($rec.arch -eq 32) {
    $rec.experimental = $true
    $xdir = Join-Path $ResultsDir "$runId-experimental"; $null = New-Item -ItemType Directory -Path $xdir -Force
    if ($launcherRun) { $launcherRun.Proc.Refresh(); Set-Content (Join-Path $xdir 'launcher-output.txt') ((Get-Content $launcherRun.Out -Raw -ea 0) + "`r`n" + (Get-Content $launcherRun.Err -Raw -ea 0)) }
    $gameFolderName = Split-Path $gameDir -Leaf
    $steamLog = 'C:\Program Files (x86)\Steam\logs\console_log.txt'
    if (Test-Path $steamLog) { Get-Content $steamLog -Tail 4000 | Where-Object { $_ -match [regex]::Escape($gameFolderName) -and $_ -match '^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\]' -and ([datetime]$Matches[1]) -ge $started } | Set-Content (Join-Path $xdir 'steam-console-lines.txt') }
    $exeName = [IO.Path]::GetFileNameWithoutExtension($Exe)
    Get-WinEvent -FilterHashtable @{ LogName = 'Application'; Id = 1000, 1001, 1002; StartTime = $started } -ea 0 | Where-Object { $_.Message -match [regex]::Escape($exeName) } | ForEach-Object { "{0} id={1}`r`n{2}`r`n" -f $_.TimeCreated, $_.Id, $_.Message } | Set-Content (Join-Path $xdir 'crash-events.txt')
    $xr = 'C:\ProgramData\Virtual Desktop\OpenXR.log'; if (Test-Path $xr) { Get-Content $xr -Tail 200 | Set-Content (Join-Path $xdir 'virtual-desktop-openxr-tail.txt') }
    Get-Tree $gameDir | Where-Object { -not $_.PSIsContainer -and $_.Extension -in '.log', '.txt' -and $_.LastWriteTime -ge $started -and $_.Length -le 512KB } | Select-Object -First 10 | ForEach-Object { Copy-Item $_.FullName (Join-Path $xdir ('game-' + $_.Name)) -ea 0 }
    $rec.experimentalFolder = Split-Path $xdir -Leaf
    $rec.notes = (($rec.notes + ' 32-bit: experimental, init logs kept in ' + $rec.experimentalFolder).Trim())
}
$rec.durationSec = [math]::Round(((Get-Date) - $started).TotalSeconds)
Save-Json $rec $recPath
Write-Output ("{0}: status {1}, route {2} (verified: {3}), {4}-bit, adapter delta {5} MB, DLL restore {6}. Record: {7}" -f $Label, $rec.status, $rec.route, $rec.routeVerified, $rec.arch, $(if ($rec.vram) { $rec.vram.adapterDeltaMB } else { 'n/a' }), $rec.dllRestored, $runId)
if ($sampled) { Write-Output "Now judge it in the headset, then: compat-test.ps1 -Amend $runId -Tracking ok|partial|bad -Bindings ok|partial|bad -Notes '...'" }
