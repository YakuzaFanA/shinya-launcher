# Building the Bundled OpenComposite DLL

This launcher bundles a patched build of [OpenComposite](https://gitlab.com/znixian/OpenOVR), an open-source project that translates SteamVR/OpenVR calls to OpenXR. The built DLL is not stored in git. Instead, this repo includes `opencomposite.patch` (two small edits) so anyone can rebuild it from source.

## Steps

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
   This implements `BaseCompositor::GetFrameTimeRemaining` (returning a fixed `0.0055` seconds instead of aborting on a stub) and adds a missing `#include <chrono>` in `DrvOpenXR/XrHMD.cpp` so it compiles with current Visual Studio.

3. **Install the required tools**: Visual Studio with the Desktop development with C++ workload and the optional component "C++ ATL for latest build tools" (`Microsoft.VisualStudio.Component.VC.ATL`), CMake and Ninja (both ship with Visual Studio), and 7-Zip.

4. **Add the Vulkan libraries**: download `https://znix.xyz/random/vulkan-1.1.85.0-minisdk.7z` (about 1.9 MB, headers and `.lib` files only) and extract it so `libs\vulkan\Lib\vulkan-1.lib` exists inside the clone.

5. **Build** from an x64 Native Tools Command Prompt (or run `vcvars64.bat` first):
   ```
   cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
   cmake --build build
   ```
   This produces `build\bin\vrclient_x64.dll`.

6. **Copy the DLL** into the launcher project and rename it to `opencomposite\openvr_api.dll`.

7. **Update the pinned hash**: run `Get-FileHash -Algorithm SHA256 opencomposite\openvr_api.dll` and paste the hash into the `OcSha256` constant near the top of `Program.cs`. The launcher refuses any DLL whose hash does not match on purpose, and every rebuild produces a different hash, so repeat this step after each build.

8. **Test** the result with `tools\test.ps1`.

## License

OpenComposite is licensed under the GPLv3. If you share the built `openvr_api.dll`, you must also offer the matching OpenComposite source code and `opencomposite.patch`.
