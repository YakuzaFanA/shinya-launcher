# Shinya Launcher

> **Early project. Expect bugs.** It has only been tried on one PC with one headset (Quest 3S over Virtual Desktop), and only a few games have been checked in a headset. Back up your game folders before using it. Offline, single-player games only.

A small Windows app that starts PC VR games on Virtual Desktop without SteamVR. It isn't just one runtime: OpenXR games use Virtual Desktop's OpenXR runtime (VDXR), Oculus games use Virtual Desktop's Oculus runtime, and OpenVR-only games use OpenComposite on top of VDXR. On an 8 GB graphics card, idle SteamVR was measured at about 1.7 GB of video memory and 1.2 GB of RAM (one PC, one measurement). In The Walking Dead: Saints & Sinners at the main menu, total video memory in use was about 1.4 GB lower than through SteamVR (two runs each way, one PC, not measured in gameplay). The app and its files still use the code name VDXR Launcher.

This isn't a new idea. People already run OpenVR games through OpenComposite on Virtual Desktop's runtime, and OpenComposite and Virtual Desktop do the heavy lifting. I just wanted it to be simpler: pick a game, press launch, and the app works out how to start it and puts the game's files back afterwards.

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

In-headset testing of most games, a per-game memory of the route that worked, and memory comparisons beyond one game at the main menu.

## Requirements

Windows 11, Virtual Desktop Streamer installed, a Quest headset connected through Virtual Desktop.

## Download

Get `ShinyaLauncher-v0.1.1-win64.zip` from [Releases](https://github.com/YakuzaFanA/shinya-launcher/releases), unzip the whole folder and run `VdxrLauncher.exe`. It isn't code signed, so Windows may warn you.

Rather build it yourself? See [BUILD.md](BUILD.md).

## Credits and licenses

- The launcher is MIT-licensed (see `LICENSE`).
- The full GPLv3 text is in `LICENSE-GPL-3.0.txt`.
- OpenComposite is GPLv3. `opencomposite.patch` is a modification of it and is GPLv3 too. The release download includes my built, modified DLLs; their matching source is attached to the same release. If you pass on a built DLL, you must also offer its source and this patch.
- App icon: Phosphor Icons "virtual-reality" (MIT), see `assets/LICENSE-phosphor.txt`.
- Not affiliated with Virtual Desktop, Valve or Meta.
