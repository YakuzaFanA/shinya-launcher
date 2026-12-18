# VDXR launcher: how should it pick, and fall back between, launch routes?

Please read this and tell me the best course of action. Short, concrete answers please. I need a decision rule I can implement and test, not a survey.

## What the app does

A Windows app (C#, WinForms, .NET 10). It starts VR games on a Quest 3S through Virtual Desktop **without running SteamVR**. SteamVR costs about 1.2 GB of RAM and 1.7 GB of VRAM idle on this PC (measured). The GPU has 8 GB of VRAM, so that matters. Only offline, single-player games. Games with anti-cheat are never touched.

## The routes it has today

| Route | What it does | Good for |
|---|---|---|
| **Oculus** | Starts the game (through Steam when it is a Steam game) and loads Virtual Desktop's own signed injector DLL into the game process. That hands the game Virtual Desktop's Oculus runtime. This is what Virtual Desktop's "Games" tab does itself. No file in the game folder is changed. | Games that ship their own Oculus plugin (`OVRPlugin.dll`) |
| **OpenComposite** | Swaps the game's `openvr_api.dll` for a patched OpenComposite build (OpenVR calls become OpenXR), starts the game with `XR_RUNTIME_JSON` pointing at Virtual Desktop's OpenXR runtime, and puts the original DLL back after the game closes. 64-bit and 32-bit builds. | OpenVR-only games |
| **Direct** | Plain start with Virtual Desktop's OpenXR runtime forced for that process only. | OpenXR games, Unity games with an OpenXR/Oculus XR plugin |

Never done automatically: starting SteamVR.

## How it decides today (file names only, no running of the game)

- **Oculus** if: 64-bit exe, `OVRPlugin.dll` (64-bit) anywhere in the game folder, no anti-cheat file names (EasyAntiCheat, BattlEye, etc.), the Virtual Desktop injector exists and its signature is valid, and a Unity `boot.config` does **not** say `xrsdk-pre-init-library=XRSDKOpenVR`.
- **OpenComposite** if: there is an `openvr_api.dll` (64- or 32-bit) and none of `openxr_loader.dll`, `OculusXRPlugin.dll`, `UnityOpenXR.dll`.
- Oculus is tried first when both apply. Otherwise OpenComposite. Otherwise Direct.

## What I observed (real runs, one headset)

1. **Unreal game with both `OVRPlugin.dll` and `openvr_api.dll` (FNAF Help Wanted)**: worked on OpenComposite (after patches) and on Oculus.
2. **Unreal game, TWD Saints & Sinners**: OpenComposite needed many input-binding patches (action-name mismatches, an empty binding file), and 2D stick actions still do not bind. Oculus route: Quest controllers, movement and triggers work, loads faster. The game quit about 22 s in when started by hand without Steam's launch context, but ran when Steam started it.
3. **Unity game with `OculusXRPlugin.dll` + `OVRPlugin.dll` + `openvr_api.dll` (Waltz of the Wizard)**: Oculus route works, height correct. On the old Direct route it spawned on the floor.
4. **Unity fan game (Sister Location VR)**: ships `OVRPlugin.dll` too, but `boot.config` starts `XRSDKOpenVR` and the game has `SteamVR.dll` / `Unity.XR.OpenVR.dll`. So `OVRPlugin.dll` is a leftover. My first rule wrongly picked Oculus. I now check `boot.config`. **Not run yet.**
5. **Source-engine mod (Left 4 Dead 2 VR, 32-bit)**: the mod is a `d3d9.dll` proxy that imports `openvr_api.dll`. With the 32-bit OpenComposite swapped in, and also when Steam starts the game, the game process dies within 2 to 3 seconds. No crash record, and it writes no log (not even with `-condebug`). On a direct start it printed `Missing shaderapi factory ... failed during stage CONNECTION`. The 32-bit OpenComposite DLL loads fine in a bare 32-bit process. The cause is unknown.
6. **Hub game (Valve's The Lab)**: one hub exe starts mini-games from sibling folders, each with its own `openvr_api.dll`. I changed the swap to cover the whole Steam game folder. **Not run yet.**

## What I plan to build

For each launch, make a ranked list of routes from the file checks above and try them in order. After a route starts, watch the game folder's processes. If everything from the game folder is gone within about 20 seconds of the first process appearing (a Steam stub handing over to the real game gets 5 seconds), treat the route as failed. Stop the injection or restore the swapped DLL right away, tell the user, and retry with the next route immediately. If nothing appears within 60 seconds, do not judge it and do not retry. If every route fails, show one clear message. Direct is only in the list for games with no `openvr_api.dll`, because starting an OpenVR game directly would start SteamVR.

## Questions

1. Is "everything from the game folder gone within 20 s" a sound failure signal? What are the false positives (short intro, launcher stubs, crash handlers, games that quit to relaunch themselves) and cheaper or better signals (exit code, a runtime session being created, a Virtual Desktop log line)?
2. Is the ranking right (Oculus, then OpenComposite, then Direct)? For games that ship **both** an Oculus plugin and `openvr_api.dll` with no clear hint, would you probe, or just rank and fall back?
3. Which other file or config hints separate "uses OpenVR" from "uses Oculus" from "uses OpenXR" in Unity and Unreal games? (I use `boot.config` for Unity. Unreal: `DefaultEngine.ini` plugin lines? `-hmd=` launch options?)
4. Should the launcher remember, per game, which route worked last and start there next time? What invalidates that memory (game update, runtime update)?
5. For the Left 4 Dead 2 case (item 5): what would you check first? I know the facts above and nothing more. A game that dies this early with no log, only when OpenComposite is swapped in.
6. Safety: any risk in retrying automatically (a DLL swapped twice, a game started twice, saves touched)? What would you add?

## Constraints to respect

- Never start SteamVR on its own. Never change system-wide settings. Always restore the game's original DLL.
- Offline single-player games only, anti-cheat games are skipped.
- Keep it small. A simple rule that is right most of the time beats a clever one.
