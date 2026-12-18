# One script that builds everything from nothing: checks your tools, clones OpenComposite, fetches its Vulkan libraries,
# builds both OpenComposite DLLs, builds the launcher, and runs the tests (fake games only, never a real game).
#   powershell -File tools\setup.ps1            (everything)
#   powershell -File tools\setup.ps1 -CheckOnly (only check that your tools are installed)
# It downloads two things, both announced when they happen: OpenComposite's source from gitlab.com (git clone) and
# the Vulkan mini SDK (1.9 MB) from znix.xyz, which is checked against a pinned SHA-256 before it is used.
param([switch]$CheckOnly, [string]$WorkDir)
$ErrorActionPreference = 'Stop'
$project = Split-Path -Parent $PSScriptRoot
if (-not $WorkDir) { $WorkDir = Join-Path $project 'build-oc' }  # git-ignored
$commit = 'cff07db'
$vulkanUrl = 'https://znix.xyz/random/vulkan-1.1.85.0-minisdk.7z'
$vulkanSha = 'c8772d35b5b6a4daa69bfd171acd36a333e533e69354348bf1bf883ea9959a99'

# 1. Tools
$problems = New-Object 'System.Collections.Generic.List[string]'
$dotnet = Get-Command dotnet -ErrorAction SilentlyContinue
if (-not $dotnet -or -not ((& dotnet --list-sdks) -match '^10\.')) { $problems.Add('.NET 10 SDK (https://dotnet.microsoft.com/download)') }
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { $problems.Add('Git') }
$sevenZip = (Get-Command 7z -ErrorAction SilentlyContinue).Source
if (-not $sevenZip -and (Test-Path 'C:\Program Files\7-Zip\7z.exe')) { $sevenZip = 'C:\Program Files\7-Zip\7z.exe' }
if (-not $sevenZip) { $problems.Add('7-Zip') }
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vs = if (Test-Path $vswhere) { & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath }
if (-not $vs) { $problems.Add('Visual Studio with the "Desktop development with C++" workload') }
elseif (-not (Test-Path (Join-Path $vs 'VC\Tools\MSVC')) -or -not (Get-ChildItem (Join-Path $vs 'VC\Tools\MSVC') -Recurse -Filter atlbase.h -ErrorAction SilentlyContinue | Select-Object -First 1)) { $problems.Add('the Visual Studio component "C++ ATL for latest build tools"') }
if (-not (Test-Path 'C:\Program Files\Virtual Desktop Streamer')) { Write-Warning 'Virtual Desktop Streamer is not installed. The build works, but the launcher needs it to run games.' }
if ($problems.Count -gt 0) { Write-Output 'Missing:'; $problems | ForEach-Object { Write-Output "  - $_" }; exit 1 }
Write-Output 'All tools found.'
if ($CheckOnly) { exit 0 }

# 2. OpenComposite source at the commit the patch is for
$src = Join-Path $WorkDir 'OpenOVR'
$null = New-Item -ItemType Directory -Path $WorkDir -Force
if (-not (Test-Path (Join-Path $src '.git'))) {
    Write-Output 'Downloading OpenComposite source from gitlab.com ...'
    git clone --branch openxr --recurse-submodules https://gitlab.com/znixian/OpenOVR.git $src
    if ($LASTEXITCODE -ne 0) { throw 'git clone failed' }
}
git -C $src checkout --quiet $commit
if ($LASTEXITCODE -ne 0) { throw "Could not check out $commit" }
git -C $src submodule update --init --quiet
if ($LASTEXITCODE -ne 0) { throw 'git submodule update failed' }

# 3. Vulkan libraries, checked against the pinned hash before anything is extracted
$vkLib = Join-Path $src 'libs\vulkan\Lib\vulkan-1.lib'
if (-not (Test-Path $vkLib)) {
    $archive = Join-Path $WorkDir 'vulkan-minisdk.7z'
    Write-Output "Downloading $vulkanUrl (1.9 MB) ..."
    Invoke-WebRequest -Uri $vulkanUrl -OutFile $archive -UseBasicParsing
    $got = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLower()
    if ($got -ne $vulkanSha) { Remove-Item -LiteralPath $archive -Force; throw "The Vulkan archive does not match the pinned hash ($got). Not used." }
    $tmp = Join-Path $WorkDir 'vulkan-extract'
    if (Test-Path $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
    & $sevenZip x $archive "-o$tmp" -y | Out-Null
    if ($LASTEXITCODE -ne 0) { throw '7-Zip could not extract the Vulkan archive' }
    $null = New-Item -ItemType Directory -Path (Join-Path $src 'libs') -Force
    Copy-Item -LiteralPath (Join-Path $tmp 'vulkan') -Destination (Join-Path $src 'libs\vulkan') -Recurse -Force
    if (-not (Test-Path $vkLib)) { throw 'The Vulkan archive did not contain Lib\vulkan-1.lib' }
}

# 4. Both OpenComposite DLLs, copied into opencomposite\ and pinned in Program.cs
& (Join-Path $PSScriptRoot 'build-opencomposite.ps1') -Source $src

# 5. The launcher
Push-Location $project
try {
    dotnet publish -c Release -o out
    if ($LASTEXITCODE -ne 0) { throw 'dotnet publish failed' }
    # 6. Tests: fake games only
    & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'test.ps1') -Exe (Join-Path $project 'out\VdxrLauncher.exe')
    if ($LASTEXITCODE -ne 0) { throw 'Some tests failed. Do not use this build.' }
} finally { Pop-Location }
Write-Output "Done. Run $project\out\VdxrLauncher.exe"
