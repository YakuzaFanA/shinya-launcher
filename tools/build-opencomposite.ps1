# Builds the patched OpenComposite for 64-bit and 32-bit games, copies the two DLLs into opencomposite\, and
# writes their SHA-256 hashes into Program.cs (the launcher refuses any other build).
#   powershell -File tools\build-opencomposite.ps1 -Source C:\path\to\OpenOVR
# -Source is a clone made with the steps in BUILD.md (steps 1, 3 and 4). -SkipBuild only copies and pins what is already built.
# -Project is only for testing the script against a copy of the project.
param(
    [Parameter(Mandatory = $true)][string]$Source,
    [string]$Project,
    [switch]$SkipBuild
)
$ErrorActionPreference = 'Stop'
if (-not $Project) { $Project = Split-Path -Parent $PSScriptRoot }
$Source = (Resolve-Path -LiteralPath $Source).ProviderPath
$patch = Join-Path $Project 'opencomposite.patch'
$out64 = Join-Path $Source 'build\bin\vrclient_x64.dll'
$out32 = Join-Path $Source 'build32\bin\vrclient.dll'

if (-not $SkipBuild) {
    $head = (git -C $Source rev-parse --short HEAD).Trim()
    if ($head -ne 'cff07db') { throw "The clone is at $head, the patch is for cff07db. Run: git checkout cff07db" }
    # Apply the patch once. If it is already there, the reverse check passes and nothing changes.
    # This check is expected to fail on a clean clone; Windows PowerShell 5.1 would stop the script on that message.
    $prefs = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    git -C $Source apply --reverse --check $patch 2>$null
    $alreadyApplied = ($LASTEXITCODE -eq 0)
    $ErrorActionPreference = $prefs
    if (-not $alreadyApplied) {
        git -C $Source apply --check $patch
        if ($LASTEXITCODE -ne 0) { throw 'The patch does not apply to this clone (changed files?). Use a clean checkout of cff07db.' }
        git -C $Source apply $patch
    }
    if (-not (Test-Path -LiteralPath (Join-Path $Source 'libs\vulkan\Lib\vulkan-1.lib'))) { throw 'libs\vulkan\Lib\vulkan-1.lib is missing. See BUILD.md step 4.' }
    $vs = & "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -latest -property installationPath
    if (-not $vs) { throw 'Visual Studio with the C++ workload was not found.' }
    foreach ($b in @(@{ Bat = 'vcvars64.bat'; Dir = 'build' }, @{ Bat = 'vcvars32.bat'; Dir = 'build32' })) {
        $vcvars = Join-Path $vs "VC\Auxiliary\Build\$($b.Bat)"
        $cmd = "`"$vcvars`" && cd /d `"$Source`" && cmake -S . -B $($b.Dir) -G Ninja -DCMAKE_BUILD_TYPE=Release && cmake --build $($b.Dir)"
        cmd /c $cmd
        if ($LASTEXITCODE -ne 0) { throw "Build failed in $($b.Dir)" }
    }
}
foreach ($f in $out64, $out32) { if (-not (Test-Path -LiteralPath $f)) { throw "Not built: $f" } }

$dest = Join-Path $Project 'opencomposite'
$null = New-Item -ItemType Directory -Path $dest -Force
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
foreach ($pair in @(@($out64, 'openvr_api.dll'), @($out32, 'openvr_api32.dll'))) {
    $to = Join-Path $dest $pair[1]
    if (Test-Path -LiteralPath $to) { Copy-Item -LiteralPath $to -Destination "$to.$stamp.bak" } # keep the DLL being replaced
    Copy-Item -LiteralPath $pair[0] -Destination $to -Force
}

# Pin the new hashes in Program.cs, then show them.
$prog = Join-Path $Project 'Program.cs'
$text = [IO.File]::ReadAllText($prog)
$h64 = (Get-FileHash -LiteralPath (Join-Path $dest 'openvr_api.dll') -Algorithm SHA256).Hash.ToLower()
$h32 = (Get-FileHash -LiteralPath (Join-Path $dest 'openvr_api32.dll') -Algorithm SHA256).Hash.ToLower()
$new = [regex]::Replace($text, '(const string OcSha256 = ")[0-9a-f]{64}(")', "`${1}$h64`${2}")
$new = [regex]::Replace($new, '(const string OcSha256x86 = ")[0-9a-f]{64}(")', "`${1}$h32`${2}")
if ($new -ne $text) { [IO.File]::WriteAllText($prog, $new) }
"64-bit  $h64"
"32-bit  $h32"
if ($new -eq $text) { 'Program.cs already had these hashes.' } else { 'Program.cs updated. Rebuild the launcher and run tools\test.ps1.' }
