# VDXR Launcher

> **Early project. Expect bugs.** It has only been tried on one PC with one headset (Quest 3S over Virtual Desktop), and only a few games have been checked in a headset. Back up your game folders before using it. Offline, single-player games only.

A small Windows app that starts VR games on Virtual Desktop's own runtime, so SteamVR does not have to run. On an 8 GB graphics card, idle SteamVR was measured at about 1.7 GB of video memory and 1.2 GB of RAM (one PC, one measurement). How much a game actually saves has not been measured yet.

## How it starts a game

The launcher looks at the game's files and picks the best way, best first:

| Game | Route |
|---|---|
| Ships its own Oculus plugin | Virtual Desktop's Oculus runtime (the same thing its Games tab does). No files are changed. |
| Native OpenXR | Started with Virtual Desktop's OpenXR runtime for that process only. No files are changed. |
| OpenVR only | [OpenComposite](https://gitlab.com/znixian/OpenOVR) translates OpenVR to OpenXR. This is the only route that replaces a file: the game's `openvr_api.dll`. |

If a game closes right away, the launcher puts everything back and tries the next route.

## Safety rules

- The original `openvr_api.dll` is backed up and put back when the game closes. A recovery record with file hashes is kept outside the game folder, and a backup that no longer matches is never restored over the game.
- Games that look like they have anti-cheat are never touched. This check goes by file names, so it cannot prove a game is safe. Stay offline.
- No system-wide settings are changed. SteamVR is never started.

## Not done yet

In-headset testing of most games, a per-game memory of the route that worked, and a proper memory comparison against SteamVR.

## Requirements

Windows 11, Virtual Desktop Streamer installed, a Quest headset connected through Virtual Desktop.

## Build

See [BUILD.md](BUILD.md). Tests: `powershell -File tools\test.ps1 -Exe .\out\VdxrLauncher.exe` (fake games only).

## Credits and licenses

- The launcher is MIT-licensed (see `LICENSE`).
- The full GPLv3 text is in `LICENSE-GPL-3.0.txt`.
- OpenComposite is GPLv3. `opencomposite.patch` is a modification of it and is GPLv3 too. No built OpenComposite DLL is included: you build your own (see BUILD.md). If you pass on a built DLL, you must also offer its source and this patch.
- App icon: Phosphor Icons "virtual-reality" (MIT), see `assets/LICENSE-phosphor.txt`.
- Not affiliated with Virtual Desktop, Valve or Meta.
