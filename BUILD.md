# Building the Bundled OpenComposite DLL

## Short version

**Easy way:** after installing the tools below, run `powershell -File tools\setup.ps1`. It does all five steps. It downloads OpenComposite's source from gitlab.com and a 1.9 MB Vulkan archive from znix.xyz (checked against a pinned hash), and prints each download first. `-CheckOnly` only checks your tools.

You build everything yourself. You need Windows 11, the [.NET 10 SDK](https://dotnet.microsoft.com/download), Visual Studio with the "Desktop development with C++" workload (plus the ATL component), Git, 7-Zip, and Virtual Desktop Streamer.

1. Clone OpenComposite and check out the commit the patch is for. Add its Vulkan libraries. Steps 1, 3 and 4 below.
2. From this folder, build both OpenComposite DLLs and pin their hashes:
   `powershell -File tools\build-opencomposite.ps1 -Source C:\path\to\OpenOVR`
3. Build the launcher: `dotnet publish -c Release -o out`
4. Test it. This only starts fake games, never a real one: `powershell -File tools\test.ps1 -Exe .\out\VdxrLauncher.exe`
5. Run `out\VdxrLauncher.exe`.

Do step 2 before step 3, because the launcher refuses any OpenComposite DLL whose hash it does not know.

This launcher bundles a patched build of [OpenComposite](https://gitlab.com/znixian/OpenOVR), an open-source project that translates SteamVR/OpenVR calls to OpenXR. The built DLL is not stored in git. Instead, this repo includes `opencomposite.patch` so anyone can rebuild it from source.

The launcher needs two builds: 64-bit for 64-bit games and 32-bit for 32-bit games. Both come from the same patched source.

## Quick way

Do steps 1, 3 and 4 below, then run this from the launcher folder. It applies the patch, builds both, copies the DLLs into `opencomposite\` and writes their hashes into `Program.cs`:

```
powershell -File tools\build-opencomposite.ps1 -Source C:\path\to\OpenOVR
```

Then rebuild the launcher and run `tools\test.ps1`. Everything is local; nothing is downloaded by the script.

## Steps (by hand)

1. **Get the source** (`openxr` branch, commit `cff07db`):
   ```
   git clone --branch openxr --recurse-submodules https://gitlab.com/znixian/OpenOVR.git
   cd OpenOVR
   git checkout cff07db
   git submodule update --init
   ```

2. **Apply the patch** from inside the clone:
   ```
   git apply <path to opencomposite.patch>
   ```
   The patch edits eight files: `VRHeadsetView` is exported (Unity's OpenVR XR plugin will not load without it); upside-down eye pictures are submitted upright with flipped view angles (otherwise VDXR shows black); `GetFrameTimeRemaining` returns a fixed value instead of aborting; action names that differ only by a space or underscore are matched; empty default binding files are skipped; head-locked overlays follow the head; the standing origin is centred on the player once tracking settles and again after a system recentre (optional forward shift read from `%APPDATA%\VdxrLauncher\recenter-forward.txt`); and a missing `#include <chrono>` is added so it compiles with current Visual Studio.

3. **Install the required tools**: Visual Studio with the Desktop development with C++ workload and the optional component "C++ ATL for latest build tools" (`Microsoft.VisualStudio.Component.VC.ATL`), CMake and Ninja (both ship with Visual Studio), and 7-Zip.

4. **Add the Vulkan libraries**: download `https://znix.xyz/random/vulkan-1.1.85.0-minisdk.7z` (about 1.9 MB, headers and `.lib` files only) and extract it so `libs\vulkan\Lib\vulkan-1.lib` exists inside the clone.

5. **Build 64-bit** from an x64 Native Tools Command Prompt (or run `vcvars64.bat` first):
   ```
   cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
   cmake --build build
   ```
   This produces `build\bin\vrclient_x64.dll`.

6. **Build 32-bit** the same way from an x86 prompt (or `vcvars32.bat` first), into a separate folder:
   ```
   cmake -S . -B build32 -G Ninja -DCMAKE_BUILD_TYPE=Release
   cmake --build build32
   ```
   This produces `build32\bin\vrclient.dll`.

7. **Copy the DLLs** into the launcher project: `vrclient_x64.dll` as `opencomposite\openvr_api.dll`, and `vrclient.dll` as `opencomposite\openvr_api32.dll`.

8. **Update the pinned hashes**: run `Get-FileHash -Algorithm SHA256` on each and paste them into `OcSha256` (64-bit) and `OcSha256x86` (32-bit) near the top of `Program.cs`. The launcher refuses any DLL whose hash does not match on purpose, and every rebuild produces a different hash, so repeat this after each build.

9. **Test** the result with `tools\test.ps1`.

## License

OpenComposite is licensed under the GPLv3. If you share the built `openvr_api.dll`, you must also offer the matching OpenComposite source code and `opencomposite.patch`.
