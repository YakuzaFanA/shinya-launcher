# Project status

Early project. Written as a pause point: what changed, what was fixed, what has been tested, and what is still open. Everything here was tested with fake games on one PC unless it says otherwise. No claim below is a headset result unless it says so.

## What it does

Starts PC VR games on a Quest through Virtual Desktop without starting SteamVR. It picks the route from the game's files, best first:

1. **Oculus**: the game ships its own Oculus plugin. Virtual Desktop's signed injector is loaded into the game, like the Games tab does. No files change.
2. **Direct**: native OpenXR. Started with Virtual Desktop's OpenXR runtime for that process only. No files change.
3. **OpenComposite**: OpenVR-only game. The game's `openvr_api.dll` is swapped for a patched OpenComposite build and restored afterwards (hash-checked backup and a recovery record).

If a game closes right away, the change is undone and the next route is tried. Games with anti-cheat are never touched.

## Changes since the first working version

**Routing and launching**
- Ranked route list (`PlanRoutes`, `--plan`) and automatic retry on the next route (`--launch --auto`; the window uses it too). A route counts as failed when everything from the game folder is gone within 20 seconds of appearing.
- Steam games start through Steam when needed, so the game keeps its own launch options.
- Game scope for Steam games is the whole `steamapps\common\<game>` folder, so hub games (mini-games in sibling folders) are covered.
- A Unity game whose `boot.config` starts OpenVR is no longer sent to the Oculus route because of a leftover Oculus DLL.
- 32-bit OpenVR games get a 32-bit build of the same patched OpenComposite.

**Safety**
- Recovery journal: before a swap, the hashes of the original and the replacement are saved outside the game folder. A restore refuses to put back a backup that no longer matches and keeps both files.
- Anti-cheat markers are scanned with no depth limit and checked on the plan, normal and forced launches, retries, and the swap itself. A restore is never blocked by a marker that appeared later.
- A failed cleanup stops the retry, and the final error is shown.
- Pending recovery records are processed at startup, before the window opens.
- A restore waits up to 5 seconds for game processes to exit before giving up.
- The journal is validated before a swap is reused; a removed DLL does not strand it.

**Project and tooling**
- Test suite: 27 cases, fake games only (`tools\test.ps1`).
- Compatibility harness (`tools\compat-test.ps1`): records architecture, route, anti-cheat skips, restore, and memory/CPU/GPU for a game with and without SteamVR.
- `tools\build-opencomposite.ps1` builds both OpenComposite DLLs and pins their hashes. `tools\setup.ps1` does everything from a fresh clone (tested once from a clean clone: all tests passed).
- README, BUILD.md, MIT license for the launcher, GPLv3 header and license text for `opencomposite.patch`. No OpenComposite binary is shipped; people build their own.
- App icon (Phosphor, MIT) and a Start menu shortcut script.

## Bugs found and fixed along the way

- Setup script stopped on an expected git error (Windows PowerShell 5.1 turns redirected error text into a stop). Fixed.
- The setup work folder was compiled into the launcher. Fixed with project excludes.
- A restore right after a launch failed with "game still running" for a moment. Fixed with the 5-second wait, plus a test.
- Several test-harness bugs (empty path defaults, wrong comparison types, strict-mode errors). Fixed.

## Tested (fake games only)

- 27 of 27 cases pass on the current code in a clean scratch clone.
- Full setup from a fresh clone: pass (the build is not byte-identical to ours, so hashes get re-pinned).

## Findings

- **No-swap OpenComposite loading looks possible.** With the `VR_OVERRIDE` environment variable pointing at a folder with `bin\vrclient_x64.dll` (our OpenComposite build), an unmodified OpenVR loader (Help Wanted's copy) loaded our DLL and OpenComposite started initializing. No file swap, no SteamVR. The probe then hung or crashed because no headset session was running. **Untested:** a real game, a headset session, other loader versions (older ones may not honor the variable), 32-bit.
- Nothing public was found that combines all three routes with per-process runtime selection, retry, and a reversible hash-checked swap. This is "not found", not proof.
- Gemini's claim that `VirtualDesktop.Streamer.exe "<game.exe>"` makes Virtual Desktop do the injection itself is **unverified**. If true it is safer than loading the injector ourselves.

## Headset results (2026-12-18)

One PC, 8 GB graphics card, Quest 3S over Virtual Desktop 1.34.25. Two runs each way, main menu only, 60 s after the game appeared.

**SteamVR on its own, idle:** about 1.9 GB of extra GPU memory (1.7 to 1.8 GB in its own processes) and about 1.3 GB of RAM in its processes.

**The Walking Dead: Saints & Sinners** (Oculus route, no files changed):

| | Via SteamVR | Through the launcher | Saved |
|---|---|---|---|
| Total GPU memory in use | about 4.7 GB | about 3.3 GB | about 1.4 GB |
| GPU memory, game + VR processes | 4,364 MB | 2,466 MB | 1,898 MB |
| RAM, game + VR processes | 4,167 MB | 2,808 MB | 1,359 MB |
| CPU | 7.5 to 8.2% | 5.4 to 5.5% | lower |
| GPU load | 36 to 41% | 41 to 44% | no clear gain |

Through the launcher: SteamVR never started, Virtual Desktop's injector was loaded, the game files were unchanged, and picture, tracking, height and controls were fine in both runs.

Quote the 1.4 GB figure: the per-process counters can overcount. Limits: one game, main menu only, not gameplay. Steam was open before the SteamVR runs and closed before the launcher runs (the launcher starts it again before the samples).

**Google Earth VR** (OpenComposite route, DLL swap), one run each way, so provisional:

| | Via SteamVR | Through the launcher | Saved |
|---|---|---|---|
| Total GPU memory added | 2,647 MB | 1,563 MB | about 1.1 GB |
| RAM, game + VR processes | 4,794 MB | 3,385 MB | 1,409 MB |

The swap worked, the game loaded our DLL, SteamVR never started, and the original DLL was back afterwards (same fingerprint, no leftovers). Picture and tracking were fine. Left and right hands are swapped, but also through SteamVR, so the swap is not the cause. Through the launcher the game's process kept running after its window closed and had to be stopped by hand; this did not happen through SteamVR. One run each, cause unknown.

**Open Brush** (OpenXR direct to VDXR), one launcher run, no SteamVR comparison: Virtual Desktop's OpenXR runtime loaded, SteamVR never started, no files changed, picture, tracking and controls fine. It added about 1.7 GB of GPU memory.

**Sister Location VR** (fan game, Unity with the OpenVR plugin, DLL swap): at first the game stayed open with no window, because Unity's `XRSDKOpenVR.dll` imports `VRHeadsetView` from `openvr_api.dll` and our OpenComposite build did not export it. The patch now exports it (both 64 and 32-bit). After that: Virtual Desktop's runtime loaded, SteamVR never started, picture, height and controls were fine, and the original DLL came back. Only tried with this one game.

## Random games (2026-12-19)

Picked without regard to the launcher, all from itch.io, headset check by eye. No memory numbers.

| Game | Kind | Route | Result |
|---|---|---|---|
| FlickBlocks | Unity, OpenXR | direct | worked |
| Physics Playground | Unity, Oculus + OpenVR files | Oculus first, then swap (which one ran was not checked) | worked |
| VNAF | Unity 2018.2, old OpenVR | swap | black screen, then worked after the fix below |
| EchoCoreVR | Unreal, OpenXR | direct | showed correctly, lagged (not measured) |
| Pulse Slicer | Unreal, OpenXR | direct | reported working with the others, not checked separately |
| Carrier Guardian | Unreal, OpenXR | direct | worked, but only when started with `-vr`; the window has no way to pass it yet |

**Fixed: black screen for upside-down pictures.** VNAF submits its picture flipped (`vMin > vMax`). That became a negative image height, which Virtual Desktop's runtime rejects (error -25) on every frame. The patch now submits the area upright and swaps the up and down view angles. OpenComposite's `invertUsingShaders` setting was not a fix: it failed on this game's texture format.

**Open: one freeze.** VNAF froze once while OpenComposite restarted the session for controller setup. The next runs got through it. Cause unknown.

**Added:** a game whose plugin needs a function our `openvr_api.dll` lacks is now refused before any file changes, and a route that only worked as the fallback is remembered per game (`--set-route` changes it).

These changes are in the v0.1.1 download.

## Not tested yet (needs the headset on and connected)

- Second runs for Google Earth VR (both ways) and a repeat check of its hang on close; an Open Brush SteamVR comparison.
- Other games: Help Wanted, Waltz of the Wizard, The Lab (folder scope), Aircar.
- The retry with a real Steam handoff, and its 20-second rule.
- The 32-bit OpenComposite build in a real game.
- The window's launch button and its title updates.
- Memory savings in gameplay and in other games.

## Open work

**Safety (patch in review)**
- Flush the journal to disk when it is written.
- Recover from a corrupt journal when a valid backup exists.
- Add `start_protected_game` and VAC markers to the anti-cheat list.
- Clear error for an unreadable folder during the anti-cheat scan; scan once per launch instead of several times.

**Features**
- Remembered route per game (confirmed by the user, cleared when the game updates).
- No-swap OpenComposite route using `VR_OVERRIDE`, with the swap as the fallback.
- Try engine launch flags (for example Unity's `-vrmode`) before any file change.
- Games from other stores (only Steam folders get whole-folder scope today); non-default Virtual Desktop install path; long paths; admin-started games.
- GUI: cancel during a launch, safe close mid-launch.
- Later: a light in-VR menu (a floating game list picked with a controller, as small as possible on video memory).

**Known limits**
- Routing and anti-cheat detection go by file names.
- A game closed by the user within 20 seconds counts as a failed route.
- A crash mid-swap leaves the replacement until the launcher next starts.
- Left 4 Dead 2 (32-bit Source mod) is not supported yet; it closed 2 to 3 seconds after starting and the cause was never found. Mod-style games are a test category for later.
- The pinned OpenComposite base is an old commit of an unstable branch.

## Target

A working release by Dec 25, with an honest tested-games table. Anything not tested in a headset by then is marked as untested.
