[CmdletBinding()]
param(
    [string]$Exe = '.\out\VdxrLauncher.exe'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) {
    Write-Output ("FAIL: setup (launcher exe not found: {0})" -f $Exe)
    exit 1
}

$exeFullPath = (Resolve-Path -LiteralPath $Exe).ProviderPath
$launcherDir = Split-Path -Parent $exeFullPath
$bundledOcDll = Join-Path $launcherDir 'opencomposite\openvr_api.dll'

if (-not (Test-Path -LiteralPath $bundledOcDll -PathType Leaf)) {
    Write-Output ("FAIL: setup (bundled OpenComposite DLL not found: {0})" -f $bundledOcDll)
    exit 1
}

$sysDir = if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    'C:\Windows\Sysnative'
} else {
    'C:\Windows\System32'
}

$srcExe = Join-Path $sysDir 'hostname.exe'
$srcVersionDll = Join-Path $sysDir 'version.dll'
$srcWininetDll = Join-Path $sysDir 'wininet.dll'

foreach ($fixtureSrc in @($srcExe, $srcVersionDll, $srcWininetDll)) {
    if (-not (Test-Path -LiteralPath $fixtureSrc -PathType Leaf)) {
        Write-Output ("FAIL: setup (missing system fixture file: {0})" -f $fixtureSrc)
        exit 1
    }
}

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("vdxr-test-{0}" -f ([Guid]::NewGuid().ToString('N')))
$ioDir = Join-Path $tempRoot '_io'
$createdJunctions = New-Object 'System.Collections.Generic.List[string]'
$script:FailedCount = 0

function Get-FileSha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Add-TrailingByte {
    param([Parameter(Mandatory = $true)][string]$Path)
    Set-ItemProperty -LiteralPath $Path -Name IsReadOnly -Value $false
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write)
    try {
        $fs.WriteByte(0)
    } finally {
        $fs.Dispose()
    }
}

function New-TrackedJunction {
    param(
        [Parameter(Mandatory = $true)][string]$LinkPath,
        [Parameter(Mandatory = $true)][string]$TargetPath
    )
    $null = New-Item -ItemType Junction -Path $LinkPath -Target $TargetPath
    $createdJunctions.Add($LinkPath)
}

function Invoke-Launcher {
    param(
        [Parameter(Mandatory = $true)][string]$ExePath,
        [Parameter(Mandatory = $true)][string[]]$CliArgs,
        [int]$WaitAfterSeconds = 0
    )
    $id = [Guid]::NewGuid().ToString('N')
    $outFile = Join-Path $ioDir ("out_{0}.txt" -f $id)
    $errFile = Join-Path $ioDir ("err_{0}.txt" -f $id)

    $proc = Start-Process -FilePath $ExePath -ArgumentList $CliArgs -Wait -PassThru -WindowStyle Hidden -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    if ($WaitAfterSeconds -gt 0) {
        Start-Sleep -Seconds $WaitAfterSeconds
    }

    $stdout = if (Test-Path -LiteralPath $outFile) { [System.IO.File]::ReadAllText($outFile) } else { '' }
    $stderr = if (Test-Path -LiteralPath $errFile) { [System.IO.File]::ReadAllText($errFile) } else { '' }

    return [PSCustomObject]@{
        ExitCode = $proc.ExitCode
        StdOut   = $stdout
        StdErr   = $stderr
    }
}

function Write-CaseResult {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string[]]$Failures
    )
    if ($null -eq $Failures -or $Failures.Count -eq 0) {
        Write-Output ("PASS: {0}" -f $Name)
    } else {
        $script:FailedCount++
        Write-Output ("FAIL: {0} ({1})" -f $Name, ($Failures -join '; '))
    }
}

try {
    $null = New-Item -ItemType Directory -Path $ioDir -Force

    $bundledOcHash = Get-FileSha256 $bundledOcDll
    $origDllHash = Get-FileSha256 $srcVersionDll
    $altDllHash = Get-FileSha256 $srcWininetDll

    # 1. Bad paths (relative, drive-relative, UNC, non-.exe)
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $case1Dir = Join-Path $tempRoot 'case1-bad-paths'
        $null = New-Item -ItemType Directory -Path $case1Dir -Force
        $notExeFile = Join-Path $case1Dir 'notexe.txt'
        [System.IO.File]::WriteAllText($notExeFile, 'x')

        $badPaths = @(
            @{ Kind = 'relative';       Path = 'relative\G.exe' },
            @{ Kind = 'drive-relative'; Path = 'C:foo.exe' },
            @{ Kind = 'unc';            Path = '\\server\share\x.exe' },
            @{ Kind = 'non-exe';        Path = $notExeFile }
        )

        foreach ($bp in $badPaths) {
            $q = '"{0}"' -f $bp.Path

            $resLaunch = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', $q)
            if ($resLaunch.ExitCode -ne 1) {
                $failures.Add("--launch $($bp.Kind) exited $($resLaunch.ExitCode), expected 1")
            } elseif ([string]::IsNullOrWhiteSpace($resLaunch.StdErr)) {
                $failures.Add("--launch $($bp.Kind) had empty stderr")
            }

            $resRestore = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--restore', $q)
            if ($resRestore.ExitCode -ne 1) {
                $failures.Add("--restore $($bp.Kind) exited $($resRestore.ExitCode), expected 1")
            }

            $resNeedsOc = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--needs-oc', $q)
            if ($resNeedsOc.ExitCode -ne 1) {
                $failures.Add("--needs-oc $($bp.Kind) exited $($resNeedsOc.ExitCode), expected 1")
            }
        }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'bad-paths' -Failures $failures.ToArray()

    # 2. Scan fake library
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $case2Dir = Join-Path $tempRoot 'case2-scan'
        $libDir = Join-Path $case2Dir 'Library'
        $outsideDir = Join-Path $case2Dir 'Outside'

        $gameA = Join-Path $libDir 'GameA'
        $gameAPlugins = Join-Path $gameA 'A_Data\Plugins\x86_64'
        $gameB = Join-Path $libDir 'GameB'
        $gameC = Join-Path $libDir 'GameC'
        $gameD = Join-Path $libDir 'GameD'
        $gameE = Join-Path $libDir 'GameE'

        foreach ($dir in @($gameAPlugins, $gameB, $gameC, $gameD, $gameE, $outsideDir)) {
            $null = New-Item -ItemType Directory -Path $dir -Force
        }

        Copy-Item -LiteralPath $srcExe -Destination (Join-Path $gameA 'A.exe')
        Copy-Item -LiteralPath $srcExe -Destination (Join-Path $gameA 'UnityCrashHandler64.exe')
        Copy-Item -LiteralPath $srcVersionDll -Destination (Join-Path $gameAPlugins 'openvr_api.dll')

        Copy-Item -LiteralPath $srcExe -Destination (Join-Path $gameB 'B.exe')

        Copy-Item -LiteralPath $srcExe -Destination (Join-Path $gameC 'unins000.exe')
        Copy-Item -LiteralPath $srcVersionDll -Destination (Join-Path $gameC 'openxr_loader.dll')

        Copy-Item -LiteralPath $srcExe -Destination (Join-Path $gameD 'D.exe')
        Copy-Item -LiteralPath $srcVersionDll -Destination (Join-Path $gameD 'openxr_loader.dll')

        Copy-Item -LiteralPath $srcVersionDll -Destination (Join-Path $outsideDir 'openvr_api.dll')
        Copy-Item -LiteralPath $srcExe -Destination (Join-Path $gameE 'E.exe')
        New-TrackedJunction -LinkPath (Join-Path $gameE 'link') -TargetPath $outsideDir

        $q = '"{0}"' -f $libDir
        $res = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--scan', $q)
        if ($res.ExitCode -ne 0) {
            $failures.Add("--scan exited $($res.ExitCode), expected 0")
        } else {
            $actual = @($res.StdOut -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
            $expected = @(
                (Join-Path $gameA 'A.exe'),
                (Join-Path $gameD 'D.exe')
            )
            $actualNorm = @($actual | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object)
            $expectedNorm = @($expected | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object)

            if (($actualNorm -join '|') -ne ($expectedNorm -join '|')) {
                $failures.Add("expected [$($expected -join ', ')], got [$($actual -join ', ')]")
            }
        }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'scan' -Failures $failures.ToArray()

    # 3. needs-oc
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $case3Dir = Join-Path $tempRoot 'case3-needs-oc'
        $onlyVrDir = Join-Path $case3Dir 'OnlyVR'
        $withOxrDir = Join-Path $case3Dir 'WithOXR'
        $null = New-Item -ItemType Directory -Path $onlyVrDir -Force
        $null = New-Item -ItemType Directory -Path $withOxrDir -Force

        $onlyVrExe = Join-Path $onlyVrDir 'G.exe'
        Copy-Item -LiteralPath $srcExe -Destination $onlyVrExe
        Copy-Item -LiteralPath $srcVersionDll -Destination (Join-Path $onlyVrDir 'openvr_api.dll')

        $withOxrExe = Join-Path $withOxrDir 'G.exe'
        Copy-Item -LiteralPath $srcExe -Destination $withOxrExe
        Copy-Item -LiteralPath $srcVersionDll -Destination (Join-Path $withOxrDir 'openvr_api.dll')
        Copy-Item -LiteralPath $srcWininetDll -Destination (Join-Path $withOxrDir 'openxr_loader.dll')

        $q1 = '"{0}"' -f $onlyVrExe
        $res1 = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--needs-oc', $q1)
        if ($res1.ExitCode -ne 0) {
            $failures.Add("only openvr_api.dll exited $($res1.ExitCode), expected 0")
        } elseif ($res1.StdOut.Trim() -cne 'True') {
            $failures.Add("only openvr_api.dll printed '$($res1.StdOut.Trim())', expected 'True'")
        }

        $q2 = '"{0}"' -f $withOxrExe
        $res2 = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--needs-oc', $q2)
        if ($res2.ExitCode -ne 0) {
            $failures.Add("openvr+openxr exited $($res2.ExitCode), expected 0")
        } elseif ($res2.StdOut.Trim() -cne 'False') {
            $failures.Add("openvr+openxr printed '$($res2.StdOut.Trim())', expected 'False'")
        }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'needs-oc' -Failures $failures.ToArray()

    # 4. Swap, swap again, restore
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $case4Dir = Join-Path $tempRoot 'case4-swap-restore'
        $null = New-Item -ItemType Directory -Path $case4Dir -Force
        $gameExe = Join-Path $case4Dir 'G.exe'
        $dllPath = Join-Path $case4Dir 'openvr_api.dll'
        $bakPath = Join-Path $case4Dir 'openvr_api.dll.vdxr-bak'

        Copy-Item -LiteralPath $srcExe -Destination $gameExe
        Copy-Item -LiteralPath $srcVersionDll -Destination $dllPath
        $q = '"{0}"' -f $gameExe

        $res1 = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', $q) -WaitAfterSeconds 1
        if ($res1.ExitCode -ne 0) {
            $failures.Add("first swap exited $($res1.ExitCode)")
        } else {
            if (-not (Test-Path -LiteralPath $bakPath -PathType Leaf)) {
                $failures.Add('backup missing after first swap')
            } elseif ((Get-FileSha256 $bakPath) -ne $origDllHash) {
                $failures.Add('backup does not match original after first swap')
            }
            if ((Get-FileSha256 $dllPath) -ne $bundledOcHash) {
                $failures.Add('active DLL does not match bundled OpenComposite after first swap')
            }
        }

        if ($failures.Count -eq 0) {
            $bakWriteBefore = (Get-Item -LiteralPath $bakPath).LastWriteTimeUtc
            $res2 = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', $q) -WaitAfterSeconds 1
            if ($res2.ExitCode -ne 0) {
                $failures.Add("second swap exited $($res2.ExitCode)")
            } else {
                if (-not (Test-Path -LiteralPath $bakPath -PathType Leaf)) {
                    $failures.Add('backup missing after second swap')
                } elseif ((Get-FileSha256 $bakPath) -ne $origDllHash) {
                    $failures.Add('backup changed after second swap')
                } elseif ((Get-Item -LiteralPath $bakPath).LastWriteTimeUtc -ne $bakWriteBefore) {
                    $failures.Add('backup timestamp changed after second swap')
                }
                if ((Get-FileSha256 $dllPath) -ne $bundledOcHash) {
                    $failures.Add('active DLL changed after second swap')
                }
            }
        }

        if ($failures.Count -eq 0) {
            $res3 = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--restore', $q)
            if ($res3.ExitCode -ne 0) {
                $failures.Add("restore exited $($res3.ExitCode)")
            } else {
                if ((Get-FileSha256 $dllPath) -ne $origDllHash) {
                    $failures.Add('restored DLL does not match original')
                }
                if (Test-Path -LiteralPath $bakPath) {
                    $failures.Add('backup was not removed after restore')
                }
            }
        }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'swap-and-restore' -Failures $failures.ToArray()

    # 5. Tampered bundled DLL
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $case5Dir = Join-Path $tempRoot 'case5-tampered'
        $launcherCopyDir = Join-Path $case5Dir 'launcher'
        $gameDir = Join-Path $case5Dir 'game'
        $null = New-Item -ItemType Directory -Path $case5Dir -Force
        $null = New-Item -ItemType Directory -Path $gameDir -Force

        Copy-Item -LiteralPath $launcherDir -Destination $launcherCopyDir -Recurse -Force
        $copiedExe = Join-Path $launcherCopyDir (Split-Path -Leaf $exeFullPath)
        $copiedOcDll = Join-Path $launcherCopyDir 'opencomposite\openvr_api.dll'
        Add-TrailingByte -Path $copiedOcDll

        $gameExe = Join-Path $gameDir 'G.exe'
        $dllPath = Join-Path $gameDir 'openvr_api.dll'
        $bakPath = Join-Path $gameDir 'openvr_api.dll.vdxr-bak'
        Copy-Item -LiteralPath $srcExe -Destination $gameExe
        Copy-Item -LiteralPath $srcVersionDll -Destination $dllPath

        $q = '"{0}"' -f $gameExe
        $res = Invoke-Launcher -ExePath $copiedExe -CliArgs @('--launch', '--oc', $q) -WaitAfterSeconds 1
        if ($res.ExitCode -ne 1) {
            $failures.Add("tampered launch exited $($res.ExitCode), expected 1")
        }
        if ((Get-FileSha256 $dllPath) -ne $origDllHash) {
            $failures.Add('game DLL was modified')
        }
        if (Test-Path -LiteralPath $bakPath) {
            $failures.Add('backup was created despite tampered DLL')
        }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'tampered-bundled-dll' -Failures $failures.ToArray()

    # 6. Junction inside game folder must not be followed
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $case6Dir = Join-Path $tempRoot 'case6-junction'
        $gameDir = Join-Path $case6Dir 'game'
        $outsideDir = Join-Path $case6Dir 'outside'
        $null = New-Item -ItemType Directory -Path $gameDir -Force
        $null = New-Item -ItemType Directory -Path $outsideDir -Force

        $outsideDll = Join-Path $outsideDir 'openvr_api.dll'
        $outsideBak = Join-Path $outsideDir 'openvr_api.dll.vdxr-bak'
        Copy-Item -LiteralPath $srcVersionDll -Destination $outsideDll

        $gameExe = Join-Path $gameDir 'G.exe'
        Copy-Item -LiteralPath $srcExe -Destination $gameExe
        New-TrackedJunction -LinkPath (Join-Path $gameDir 'ext') -TargetPath $outsideDir

        $q = '"{0}"' -f $gameExe
        $res = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', $q) -WaitAfterSeconds 1
        # The only openvr_api.dll is behind the junction, so the launcher must find nothing to swap and refuse.
        if ($res.ExitCode -ne 1) {
            $failures.Add("launch exited $($res.ExitCode), expected 1 (no DLL inside the game folder itself)")
        }
        if ((Get-FileSha256 $outsideDll) -ne $origDllHash) {
            $failures.Add('outside DLL through junction was modified')
        }
        if (Test-Path -LiteralPath $outsideBak) {
            $failures.Add('outside backup was created through junction')
        }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'junction-not-followed' -Failures $failures.ToArray()

    # 7. Older OpenComposite build must not overwrite existing backup
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $case7Dir = Join-Path $tempRoot 'case7-older-oc'
        $null = New-Item -ItemType Directory -Path $case7Dir -Force

        $gameExe = Join-Path $case7Dir 'G.exe'
        $dllPath = Join-Path $case7Dir 'openvr_api.dll'
        $bakPath = Join-Path $case7Dir 'openvr_api.dll.vdxr-bak'

        Copy-Item -LiteralPath $srcExe -Destination $gameExe
        Copy-Item -LiteralPath $bundledOcDll -Destination $dllPath
        Add-TrailingByte -Path $dllPath
        Copy-Item -LiteralPath $srcVersionDll -Destination $bakPath

        $q = '"{0}"' -f $gameExe
        $res = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', $q) -WaitAfterSeconds 1
        if ($res.ExitCode -ne 0) {
            $failures.Add("launch exited $($res.ExitCode), expected 0")
        }
        if (-not (Test-Path -LiteralPath $bakPath -PathType Leaf)) {
            $failures.Add('backup missing after launch')
        } elseif ((Get-FileSha256 $bakPath) -ne $origDllHash) {
            $failures.Add('backup was overwritten and no longer matches real original')
        }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'older-oc-preserves-backup' -Failures $failures.ToArray()

    # 8. Stale backup after game update
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $case8Dir = Join-Path $tempRoot 'case8-stale-backup'
        $null = New-Item -ItemType Directory -Path $case8Dir -Force

        $gameExe = Join-Path $case8Dir 'G.exe'
        $dllPath = Join-Path $case8Dir 'openvr_api.dll'
        $bakPath = Join-Path $case8Dir 'openvr_api.dll.vdxr-bak'

        Copy-Item -LiteralPath $srcExe -Destination $gameExe
        Copy-Item -LiteralPath $srcVersionDll -Destination $dllPath
        $q = '"{0}"' -f $gameExe

        $resSwap = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', $q) -WaitAfterSeconds 1
        if ($resSwap.ExitCode -ne 0) {
            $failures.Add("initial swap exited $($resSwap.ExitCode)")
        } elseif (-not (Test-Path -LiteralPath $bakPath -PathType Leaf)) {
            $failures.Add('backup not created during initial swap')
        } else {
            Copy-Item -LiteralPath $srcWininetDll -Destination $dllPath -Force
            $resRestore = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--restore', $q)
            if ($resRestore.ExitCode -ne 0) {
                $failures.Add("restore exited $($resRestore.ExitCode), expected 0")
            }
            if ((Get-FileSha256 $dllPath) -ne $altDllHash) {
                $failures.Add('updated game DLL was overwritten by stale backup')
            }
            if (Test-Path -LiteralPath $bakPath) {
                $failures.Add('stale backup was not deleted')
            }
        }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'stale-backup-after-update' -Failures $failures.ToArray()

    # 9. Restore for a deleted game folder
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $case9Dir = Join-Path $tempRoot 'case9-deleted'
        $null = New-Item -ItemType Directory -Path $case9Dir -Force
        $deletedExe = Join-Path $case9Dir 'G.exe'
        Copy-Item -LiteralPath $srcExe -Destination $deletedExe
        Remove-Item -LiteralPath $case9Dir -Recurse -Force

        $q = '"{0}"' -f $deletedExe
        $res = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--restore', $q)
        if ($res.ExitCode -ne 0) {
            $failures.Add("restore on deleted folder exited $($res.ExitCode), expected 0")
        }
        if (Test-Path -LiteralPath $case9Dir) {
            $failures.Add('deleted game folder was recreated')
        }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'restore-deleted-folder' -Failures $failures.ToArray()

    # 10. After the game closes, the game's own DLL is back and nothing is left behind (so SteamVR runs real OpenVR)
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $case10Dir = Join-Path $tempRoot 'case10-restore-on-exit'
        $null = New-Item -ItemType Directory -Path $case10Dir -Force
        $gameExe = Join-Path $case10Dir 'G.exe'
        $dllPath = Join-Path $case10Dir 'openvr_api.dll'
        Copy-Item -LiteralPath $srcExe -Destination $gameExe
        Copy-Item -LiteralPath $srcVersionDll -Destination $dllPath
        $q = '"{0}"' -f $gameExe

        $res = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', '--wait', $q)
        if ($res.ExitCode -ne 0) { $failures.Add("launch --wait exited $($res.ExitCode), expected 0") }
        if ((Get-FileSha256 $dllPath) -ne $origDllHash) { $failures.Add('game DLL was not put back after the game closed') }
        $left = @(Get-ChildItem -LiteralPath $case10Dir -Force | Where-Object { $_.Name -like '*.vdxr-*' })
        if ($left.Count -gt 0) { $failures.Add("files left behind: $($left.Name -join ', ')") }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'restored-after-game-exits' -Failures $failures.ToArray()

    # 11. A game that already has its own OpenXR or Oculus path is never touched
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $case11Dir = Join-Path $tempRoot 'case11-untouched'
        $null = New-Item -ItemType Directory -Path $case11Dir -Force
        $gameExe = Join-Path $case11Dir 'G.exe'
        $dllPath = Join-Path $case11Dir 'openvr_api.dll'
        Copy-Item -LiteralPath $srcExe -Destination $gameExe
        Copy-Item -LiteralPath $srcVersionDll -Destination $dllPath
        Copy-Item -LiteralPath $srcWininetDll -Destination (Join-Path $case11Dir 'openxr_loader.dll')
        $before = Get-ChildItem -LiteralPath $case11Dir -Force | ForEach-Object { '{0}:{1}' -f $_.Name, (Get-FileSha256 $_.FullName) }
        $q = '"{0}"' -f $gameExe

        $res = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--wait', $q) -WaitAfterSeconds 1
        if ($res.ExitCode -ne 0) { $failures.Add("launch exited $($res.ExitCode), expected 0") }
        $after = Get-ChildItem -LiteralPath $case11Dir -Force | ForEach-Object { '{0}:{1}' -f $_.Name, (Get-FileSha256 $_.FullName) }
        if (($before -join '|') -ne ($after -join '|')) { $failures.Add('files in the game folder changed') }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'openxr-game-untouched' -Failures $failures.ToArray()

    # 12. A game that hands off to a second process (Steam games do) keeps the swap until that one closes too
    $failures = New-Object 'System.Collections.Generic.List[string]'
    $watcher = $null
    try {
        $case12Dir = Join-Path $tempRoot 'case12-handoff'
        $null = New-Item -ItemType Directory -Path $case12Dir -Force
        $gameExe = Join-Path $case12Dir 'G.exe'
        $dllPath = Join-Path $case12Dir 'openvr_api.dll'
        $secondExe = Join-Path $case12Dir 'Second.exe'
        Copy-Item -LiteralPath $srcExe -Destination $gameExe                       # exits at once, like a stub
        Copy-Item -LiteralPath (Join-Path $sysDir 'ping.exe') -Destination $secondExe   # stays alive for a few seconds
        Copy-Item -LiteralPath $srcVersionDll -Destination $dllPath
        $q = '"{0}"' -f $gameExe

        $watcher = Start-Process -FilePath $exeFullPath -ArgumentList @('--launch', '--oc', '--wait', $q) -PassThru -WindowStyle Hidden
        Start-Sleep -Seconds 3                                                      # the first process is long gone by now
        $second = Start-Process -FilePath $secondExe -ArgumentList @('-n', '50', '127.0.0.1') -PassThru -WindowStyle Hidden
        Start-Sleep -Seconds 36                                                     # past the 30 s quiet window, so a plain timer cannot pass
        if ($second.HasExited) { $failures.Add('test setup: second process ended too early') }
        if ((Get-FileSha256 $dllPath) -ne $bundledOcHash) { $failures.Add('DLL was put back while the second process was still running') }
        if (-not $watcher.WaitForExit(150000)) { $failures.Add('launcher --wait did not finish within 150 seconds') }
        elseif ((Get-FileSha256 $dllPath) -ne $origDllHash) { $failures.Add('DLL was not put back after everything closed') }
    } catch {
        $failures.Add($_.Exception.Message)
    } finally {
        if ($watcher -and -not $watcher.HasExited) { Stop-Process -Id $watcher.Id -Force }
    }
    Write-CaseResult -Name 'handoff-keeps-swap-until-all-closed' -Failures $failures.ToArray()

    # 13. Launching a game that is already running is refused with a clear message and changes nothing
    $failures = New-Object 'System.Collections.Generic.List[string]'
    $running = $null
    try {
        $case13Dir = Join-Path $tempRoot 'case13-already-running'
        $null = New-Item -ItemType Directory -Path $case13Dir -Force
        $gameExe = Join-Path $case13Dir 'G.exe'
        $dllPath = Join-Path $case13Dir 'openvr_api.dll'
        $runningExe = Join-Path $case13Dir 'Running.exe'
        Copy-Item -LiteralPath $srcExe -Destination $gameExe
        Copy-Item -LiteralPath (Join-Path $sysDir 'ping.exe') -Destination $runningExe
        Copy-Item -LiteralPath $srcVersionDll -Destination $dllPath
        $running = Start-Process -FilePath $runningExe -ArgumentList @('-n', '30', '127.0.0.1') -PassThru -WindowStyle Hidden
        Start-Sleep -Seconds 1

        $q = '"{0}"' -f $gameExe
        $res = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', $q)
        if ($res.ExitCode -ne 1) { $failures.Add("exited $($res.ExitCode), expected 1") }
        if ($res.StdErr -notmatch 'already running') { $failures.Add("message did not say the game is already running: '$($res.StdErr.Trim())'") }
        if ((Get-FileSha256 $dllPath) -ne $origDllHash) { $failures.Add('game DLL was changed') }
        $left = @(Get-ChildItem -LiteralPath $case13Dir -Force | Where-Object { $_.Name -like '*.vdxr-*' })
        if ($left.Count -gt 0) { $failures.Add("files left behind: $($left.Name -join ', ')") }
    } catch {
        $failures.Add($_.Exception.Message)
    } finally {
        if ($running -and -not $running.HasExited) { Stop-Process -Id $running.Id -Force }
    }
    Write-CaseResult -Name 'refuses-already-running-game' -Failures $failures.ToArray()

    # 14. Paths that are not a plain local game exe are refused before anything touches the disk or the network
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        foreach ($bad in @('//server/share/G.exe', '\\server\share\G.exe', ('{0}\G.exe' -f [IO.Path]::GetPathRoot($tempRoot).TrimEnd('\')))) {
            $res = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', ('"{0}"' -f $bad))
            if ($res.ExitCode -ne 1) { $failures.Add("$bad exited $($res.ExitCode), expected 1") }
            if ($res.StdErr -notmatch 'Not a local game exe|own folder') { $failures.Add("$bad gave a different message: '$($res.StdErr.Trim())'") }
        }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'refuses-network-and-drive-root-paths' -Failures $failures.ToArray()

    # 15. A game that ships its own OpenComposite DLL, with no backup of ours, is left alone
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $case15Dir = Join-Path $tempRoot 'case15-own-oc'
        $null = New-Item -ItemType Directory -Path $case15Dir -Force
        $gameExe = Join-Path $case15Dir 'G.exe'
        $dllPath = Join-Path $case15Dir 'openvr_api.dll'
        Copy-Item -LiteralPath $srcExe -Destination $gameExe
        Copy-Item -LiteralPath $bundledOcDll -Destination $dllPath
        Add-TrailingByte $dllPath                                                  # an OpenComposite build that is not ours
        $before = Get-FileSha256 $dllPath
        $res = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', '--wait', ('"{0}"' -f $gameExe))
        if ((Get-FileSha256 $dllPath) -ne $before) { $failures.Add('the 3rd-party OpenComposite DLL was replaced') }
        if (Test-Path -LiteralPath ($dllPath + '.vdxr-bak')) { $failures.Add('a backup was made of a DLL we did not swap') }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'own-opencomposite-left-alone' -Failures $failures.ToArray()

    # 16. A game with a 32-bit openvr_api.dll gets the 32-bit OpenComposite build (never the 64-bit one), and --restore undoes it exactly
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $dll32 = 'C:\Windows\SysWOW64\version.dll'
        $bundled32 = Join-Path $launcherDir 'opencomposite\openvr_api32.dll'
        if (Test-Path -LiteralPath $dll32) {
            $case16Dir = Join-Path $tempRoot 'case16-32bit'
            $null = New-Item -ItemType Directory -Path $case16Dir -Force
            $gameExe = Join-Path $case16Dir 'G.exe'
            $dllPath = Join-Path $case16Dir 'openvr_api.dll'
            Copy-Item -LiteralPath $srcExe -Destination $gameExe
            Copy-Item -LiteralPath $dll32 -Destination $dllPath
            $before = Get-FileSha256 $dllPath
            $q = '"{0}"' -f $gameExe
            $needs = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--needs-oc', $q)
            if ($needs.StdOut.Trim() -ne 'True') { $failures.Add("--needs-oc said '$($needs.StdOut.Trim())' for a 32-bit OpenVR game, expected True") }
            $res = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', $q) -WaitAfterSeconds 1
            if ($res.ExitCode -ne 0) { $failures.Add("exited $($res.ExitCode), expected 0") }
            if ((Get-FileSha256 $dllPath) -ne (Get-FileSha256 $bundled32)) { $failures.Add('the active DLL is not the bundled 32-bit OpenComposite build') }
            if ((Get-FileSha256 $dllPath) -eq $bundledOcHash) { $failures.Add('a 32-bit game was given the 64-bit build') }
            $bak = $dllPath + '.vdxr-bak'
            if (-not (Test-Path -LiteralPath $bak) -or (Get-FileSha256 $bak) -ne $before) { $failures.Add('backup missing or not the original') }
            $null = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--restore', $q)
            if ((Get-FileSha256 $dllPath) -ne $before) { $failures.Add('the 32-bit DLL was not restored exactly') }
            if (@(Get-ChildItem -LiteralPath $case16Dir -Force | Where-Object { $_.Name -like '*.vdxr-*' }).Count -gt 0) { $failures.Add('files left behind') }
        }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'swaps-32bit-game-with-32bit-build-and-restores' -Failures $failures.ToArray()

    # 17. Two launches of one game at the same moment never lose the original DLL
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $case17Dir = Join-Path $tempRoot 'case17-two-launches'
        $null = New-Item -ItemType Directory -Path $case17Dir -Force
        $gameExe = Join-Path $case17Dir 'G.exe'
        $dllPath = Join-Path $case17Dir 'openvr_api.dll'
        Copy-Item -LiteralPath $srcExe -Destination $gameExe
        Copy-Item -LiteralPath $srcVersionDll -Destination $dllPath
        $q = '"{0}"' -f $gameExe
        for ($round = 1; $round -le 5; $round++) {
            $a = Start-Process -FilePath $exeFullPath -ArgumentList @('--launch', '--oc', $q) -PassThru -WindowStyle Hidden
            $b = Start-Process -FilePath $exeFullPath -ArgumentList @('--launch', '--oc', $q) -PassThru -WindowStyle Hidden
            $null = $a.WaitForExit(60000); $null = $b.WaitForExit(60000)
            $bak = $dllPath + '.vdxr-bak'
            if (-not (Test-Path -LiteralPath $bak) -or (Get-FileSha256 $bak) -ne $origDllHash) { $failures.Add("round ${round}: the backup is not the original"); break }
            $null = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--restore', $q)
            if ((Get-FileSha256 $dllPath) -ne $origDllHash) { $failures.Add("round ${round}: the original was not restored"); break }
        }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'two-launches-keep-the-original' -Failures $failures.ToArray()

    # 18. Which games get the Games-tab style launch: Oculus plugin yes (even 7 folders down), anti-cheat or no plugin no.
    #     Needs Virtual Desktop's signed injector on this PC, so it passes without checking when that is missing.
    $failures = New-Object 'System.Collections.Generic.List[string]'
    $vdInjector = 'C:\Program Files\Virtual Desktop Streamer\VirtualDesktop.Injector64.dll'
    $vdInstalled = (Test-Path -LiteralPath $vdInjector) -and ((Get-AuthenticodeSignature -LiteralPath $vdInjector).Status -eq 'Valid')
    try {
        if ($vdInstalled) {
            $plugin = 'Engine\Binaries\ThirdParty\Oculus\OVRPlugin\OVRPlugin\Win64'
            $cases = @(
                @{ Name = 'plugin';          Plugin = $true;  Extra = $null;                  Expect = 'True'  },
                @{ Name = 'no-plugin';       Plugin = $false; Extra = $null;                  Expect = 'False' },
                @{ Name = 'easyanticheat';   Plugin = $true;  Extra = 'EasyAntiCheat\x.dll';  Expect = 'False' },
                @{ Name = 'battleye';        Plugin = $true;  Extra = 'BattlEye\BEClient.dll'; Expect = 'False' },
                @{ Name = 'vrchat';          Plugin = $true;  Extra = 'VRChat.exe';           Expect = 'False' }
            )
            foreach ($c in $cases) {
                $dir = Join-Path $tempRoot ("case18-{0}" -f $c.Name)
                $null = New-Item -ItemType Directory -Path $dir -Force
                $gameExe = Join-Path $dir 'G.exe'
                Copy-Item -LiteralPath $srcExe -Destination $gameExe
                if ($c.Plugin) {
                    $null = New-Item -ItemType Directory -Path (Join-Path $dir $plugin) -Force
                    Copy-Item -LiteralPath $srcVersionDll -Destination (Join-Path $dir "$plugin\OVRPlugin.dll")
                }
                if ($c.Extra) {
                    $extra = Join-Path $dir $c.Extra
                    $null = New-Item -ItemType Directory -Path (Split-Path $extra) -Force
                    Copy-Item -LiteralPath $srcVersionDll -Destination $extra
                }
                $res = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--oculus-native', ('"{0}"' -f $gameExe))
                if ($res.StdOut.Trim() -ne $c.Expect) { $failures.Add("$($c.Name): said '$($res.StdOut.Trim())', expected $($c.Expect)") }
            }
        }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'oculus-native-only-for-plugin-games-without-anticheat' -Failures $failures.ToArray()

    # 19. A plugin game gets Virtual Desktop's injector, its openvr_api.dll is left as it was, and an anti-cheat game gets nothing
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        if ($vdInstalled) {
            $plugin = 'Engine\Binaries\ThirdParty\Oculus\OVRPlugin\OVRPlugin\Win64'
            foreach ($withAntiCheat in @($false, $true)) {
                $dir = Join-Path $tempRoot ("case19-{0}" -f $(if ($withAntiCheat) { 'anticheat' } else { 'plugin' }))
                $null = New-Item -ItemType Directory -Path (Join-Path $dir $plugin) -Force
                $gameExe = Join-Path $dir 'G.exe'
                $dllPath = Join-Path $dir 'openvr_api.dll'
                Copy-Item -LiteralPath (Join-Path $sysDir 'ping.exe') -Destination $gameExe     # stays alive for a few seconds
                Copy-Item -LiteralPath $srcVersionDll -Destination (Join-Path $dir "$plugin\OVRPlugin.dll")
                Copy-Item -LiteralPath $srcVersionDll -Destination $dllPath
                if ($withAntiCheat) {
                    $null = New-Item -ItemType Directory -Path (Join-Path $dir 'EasyAntiCheat') -Force
                    Copy-Item -LiteralPath $srcWininetDll -Destination (Join-Path $dir 'openxr_loader.dll')
                }
                $q = '"{0}"' -f $gameExe
                if ($withAntiCheat) {
                    $r = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--wait', $q)
                    if ($r.ExitCode -ne 1 -or $r.StdErr -notmatch 'anti-cheat') { $failures.Add('protected launch was not refused') }
                    if ((Get-FileSha256 $dllPath) -ne $origDllHash -or (Test-Path ($dllPath + '.vdxr-bak'))) { $failures.Add('protected files changed') }
                    continue
                }
                $launcher = Start-Process -FilePath $exeFullPath -ArgumentList @('--launch', '--wait', $q, '-n', '8', '127.0.0.1') -PassThru -WindowStyle Hidden
                Start-Sleep -Seconds 4
                $game = Get-Process -Name 'G' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $gameExe } | Select-Object -First 1
                if (-not $game) { $failures.Add("anticheat=${withAntiCheat}: the game did not start") }
                else {
                    $hasInjector = [bool](@($game.Modules) | Where-Object { $_.ModuleName -eq 'VirtualDesktop.Injector64.dll' })
                    if ($withAntiCheat -and $hasInjector) { $failures.Add('the anti-cheat game was given the injector') }
                    if (-not $withAntiCheat -and -not $hasInjector) { $failures.Add('the plugin game was not given the injector') }
                }
                $null = $launcher.WaitForExit(90000)
                if (-not $launcher.HasExited) { Stop-Process -Id $launcher.Id -Force; $failures.Add("anticheat=${withAntiCheat}: the launcher did not stop after the game closed") }
                if ((Get-FileSha256 $dllPath) -ne $origDllHash -and -not $withAntiCheat) { $failures.Add('the plugin game''s openvr_api.dll was changed') }
                if (-not $withAntiCheat -and (Test-Path -LiteralPath ($dllPath + '.vdxr-bak'))) { $failures.Add('a backup was made for the plugin game') }
            }
        }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'plugin-game-gets-the-injector-and-anticheat-game-does-not' -Failures $failures.ToArray()

    # Independent of Virtual Desktop availability. Even a forced swap must refuse.
    $failures = New-Object 'System.Collections.Generic.List[string]'
    $dir = Join-Path $tempRoot 'protected-openvr'
    $null = New-Item -ItemType Directory -Path (Join-Path $dir 'a\b\c\d\e\f\g\EasyAntiCheat') -Force
    $gameExe = Join-Path $dir 'G.exe'
    $dllPath = Join-Path $dir 'openvr_api.dll'
    Copy-Item -LiteralPath $srcExe -Destination $gameExe
    Copy-Item -LiteralPath $srcVersionDll -Destination $dllPath
    foreach ($flags in @('--plan','--launch','--launch --auto','--launch --oc','--launch --auto --oc')) {
        $cli = @($flags.Split(' ')) + @('"{0}"' -f $gameExe)
        $r = Invoke-Launcher -ExePath $exeFullPath -CliArgs $cli
        if ($r.ExitCode -ne 1 -or $r.StdErr -notmatch 'anti-cheat') { $failures.Add("not blocked: $flags") }
        if ((Get-FileSha256 $dllPath) -ne $origDllHash -or (Test-Path ($dllPath + '.vdxr-bak'))) { $failures.Add("files changed: $flags") }
    }
    Write-CaseResult -Name 'protected-openvr-all-launch-paths' -Failures $failures.ToArray()

    # 20. The compatibility harness skips an anti-cheat game without touching its folder, and a dry run only reads (architecture, route)
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $harness = Join-Path $PSScriptRoot 'compat-test.ps1'
        $resDir = Join-Path $tempRoot 'case20-results'
        $acDir = Join-Path $tempRoot 'case20-anticheat'
        $okDir = Join-Path $tempRoot 'case20-plain'
        $null = New-Item -ItemType Directory -Path (Join-Path $acDir 'EasyAntiCheat') -Force
        $null = New-Item -ItemType Directory -Path $okDir -Force
        foreach ($d in @($acDir, $okDir)) {
            Copy-Item -LiteralPath $srcExe -Destination (Join-Path $d 'G.exe')
            Copy-Item -LiteralPath $srcVersionDll -Destination (Join-Path $d 'openvr_api.dll')
        }
        $snap = { param($dir) (Get-ChildItem -LiteralPath $dir -Recurse -Force | ForEach-Object { '{0}|{1}|{2}' -f $_.FullName, $(if ($_.PSIsContainer) { 0 } else { $_.Length }), $_.LastWriteTimeUtc.Ticks }) -join "`n" }
        $acBefore = & $snap $acDir
        $okBefore = & $snap $okDir
        $out = powershell -NoProfile -ExecutionPolicy Bypass -File $harness -Exe (Join-Path $acDir 'G.exe') -Label 'AC' -ResultsDir $resDir -Launcher $exeFullPath | Out-String
        if ($out -notmatch 'SKIPPED') { $failures.Add("anti-cheat game was not skipped: $out") }
        if ((& $snap $acDir) -ne $acBefore) { $failures.Add('the anti-cheat game folder was changed') }
        $acRec = Get-ChildItem -LiteralPath $resDir -Filter '*-AC-*.json' | Select-Object -First 1
        if (-not $acRec -or (Get-Content -LiteralPath $acRec.FullName -Raw | ConvertFrom-Json).status -ne 'skipped-anticheat') { $failures.Add('no skipped-anticheat record written') }
        $null = powershell -NoProfile -ExecutionPolicy Bypass -File $harness -Exe (Join-Path $okDir 'G.exe') -Label 'Plain' -DryRun -ResultsDir $resDir -Launcher $exeFullPath | Out-String
        $okRec = Get-ChildItem -LiteralPath $resDir -Filter '*-Plain-*.json' | Select-Object -First 1
        $j = if ($okRec) { Get-Content -LiteralPath $okRec.FullName -Raw | ConvertFrom-Json }
        if (-not $j) { $failures.Add('no dry-run record written') }
        elseif ($j.arch -ne 64 -or $j.route -ne 'opencomposite' -or $j.status -ne 'dry-run') { $failures.Add("dry run said arch=$($j.arch) route=$($j.route) status=$($j.status), expected 64 / opencomposite / dry-run") }
        if ((& $snap $okDir) -ne $okBefore) { $failures.Add('a dry run changed the game folder') }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'compat-harness-skips-anticheat-untouched-and-dry-run-only-reads' -Failures $failures.ToArray()

    # 21. A Steam game's whole folder counts, not just the exe's folder (hub games start mini-games from sibling folders); a game outside Steam does not change
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $dll64 = $srcVersionDll
        $steamGame = Join-Path $tempRoot 'steamapps\common\FakeHub'
        $plainGame = Join-Path $tempRoot 'plain\FakeHub'
        foreach ($root in @($steamGame, $plainGame)) {
            $null = New-Item -ItemType Directory -Path (Join-Path $root 'Hub\bin') -Force
            $null = New-Item -ItemType Directory -Path (Join-Path $root 'MiniGame\win64') -Force
            Copy-Item -LiteralPath $srcExe -Destination (Join-Path $root 'Hub\bin\G.exe')
            Copy-Item -LiteralPath $dll64 -Destination (Join-Path $root 'MiniGame\win64\openvr_api.dll')
        }
        $sExe = Join-Path $steamGame 'Hub\bin\G.exe'; $sDll = Join-Path $steamGame 'MiniGame\win64\openvr_api.dll'
        $pExe = Join-Path $plainGame 'Hub\bin\G.exe'; $pDll = Join-Path $plainGame 'MiniGame\win64\openvr_api.dll'
        $orig = Get-FileSha256 $sDll
        $needs = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--needs-oc', ('"{0}"' -f $sExe))
        if ($needs.StdOut.Trim() -ne 'True') { $failures.Add("Steam game: --needs-oc said '$($needs.StdOut.Trim())' for a DLL in a sibling folder, expected True") }
        $null = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', ('"{0}"' -f $sExe)) -WaitAfterSeconds 1
        if ((Get-FileSha256 $sDll) -ne $bundledOcHash) { $failures.Add('Steam game: the sibling folder DLL was not swapped') }
        if (-not (Test-Path -LiteralPath ($sDll + '.vdxr-bak'))) { $failures.Add('Steam game: no backup beside the swapped DLL') }
        $null = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--restore', ('"{0}"' -f $sExe))
        if ((Get-FileSha256 $sDll) -ne $orig) { $failures.Add('Steam game: the sibling folder DLL was not restored exactly') }
        if (@(Get-ChildItem -LiteralPath $steamGame -Recurse -Force | Where-Object { $_.Name -like '*.vdxr-*' }).Count -gt 0) { $failures.Add('Steam game: files left behind') }
        # Outside Steam the scope is still only the exe's folder: a DLL elsewhere is not touched.
        $pBefore = Get-FileSha256 $pDll
        $needsP = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--needs-oc', ('"{0}"' -f $pExe))
        if ($needsP.StdOut.Trim() -ne 'False') { $failures.Add("plain folder: --needs-oc said '$($needsP.StdOut.Trim())', expected False") }
        $resP = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', ('"{0}"' -f $pExe))
        if ($resP.ExitCode -eq 0) { $failures.Add('plain folder: launch with nothing to swap in the exe folder did not refuse') }
        if ((Get-FileSha256 $pDll) -ne $pBefore) { $failures.Add('plain folder: a DLL outside the exe folder was changed') }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'steam-game-scope-is-its-whole-folder-other-games-unchanged' -Failures $failures.ToArray()

    # 22. A Unity game whose boot.config starts the OpenVR plugin is an OpenVR game even if it ships a leftover OVRPlugin.dll: OpenComposite route, never the Oculus one
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        foreach ($openVrBoot in @($true, $false)) {
            $dir = Join-Path $tempRoot ("case22-{0}" -f $(if ($openVrBoot) { 'openvr-boot' } else { 'no-boot-line' }))
            $data = Join-Path $dir 'Game_Data'
            $null = New-Item -ItemType Directory -Path (Join-Path $data 'Plugins\x86_64') -Force
            Copy-Item -LiteralPath $srcExe -Destination (Join-Path $dir 'Game.exe')
            Copy-Item -LiteralPath $srcVersionDll -Destination (Join-Path $data 'Plugins\x86_64\OVRPlugin.dll')
            Copy-Item -LiteralPath $srcVersionDll -Destination (Join-Path $data 'Plugins\x86_64\openvr_api.dll')
            $boot = "gfx-enable-gfx-jobs=1`r`nwait-for-native-debugger=0`r`n"
            if ($openVrBoot) { $boot += "xrsdk-pre-init-library=XRSDKOpenVR`r`n" }
            [System.IO.File]::WriteAllText((Join-Path $data 'boot.config'), $boot)
            $q = '"{0}"' -f (Join-Path $dir 'Game.exe')
            $native = (Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--oculus-native', $q)).StdOut.Trim()
            $needs = (Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--needs-oc', $q)).StdOut.Trim()
            if ($openVrBoot) {
                if ($native -ne 'False') { $failures.Add("OpenVR boot.config: --oculus-native said '$native', expected False") }
                if ($needs -ne 'True') { $failures.Add("OpenVR boot.config: --needs-oc said '$needs', expected True") }
            } elseif ($vdInstalled -and $native -ne 'True') {
                # control: without the boot line the same files are a plain Oculus plugin game, so the fix must not touch them
                $failures.Add("no boot line: --oculus-native said '$native', expected True")
            }
        }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'openvr-configured-unity-game-is-not-sent-to-the-oculus-route' -Failures $failures.ToArray()

    # 23. --plan: the ranked ways to start a game, from its files. Direct never appears for a game with an openvr_api.dll (it would start SteamVR).
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $plans = @(
            @{ Name = 'openvr-only';   Files = @('openvr_api.dll');                                  Expect = 'opencomposite' },
            @{ Name = 'openvr-and-xr'; Files = @('openvr_api.dll', 'openxr_loader.dll');             Expect = 'direct' },
            @{ Name = 'plain';         Files = @();                                                  Expect = 'direct' }
        )
        if ($vdInstalled) {
            $plans += @{ Name = 'oculus-and-openvr';  Files = @('OVRPlugin.dll', 'openvr_api.dll');                         Expect = 'oculus,opencomposite' }
            $plans += @{ Name = 'oculus-and-xr';      Files = @('OVRPlugin.dll', 'OculusXRPlugin.dll', 'openvr_api.dll');   Expect = 'oculus,direct' }
        }
        foreach ($c in $plans) {
            $dir = Join-Path $tempRoot ("case23-{0}" -f $c.Name)
            $null = New-Item -ItemType Directory -Path $dir -Force
            Copy-Item -LiteralPath $srcExe -Destination (Join-Path $dir 'G.exe')
            foreach ($f in $c.Files) { Copy-Item -LiteralPath $srcVersionDll -Destination (Join-Path $dir $f) }
            $got = (Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--plan', ('"{0}"' -f (Join-Path $dir 'G.exe')))).StdOut.Trim()
            if ($got -ne $c.Expect) { $failures.Add("$($c.Name): plan was '$got', expected '$($c.Expect)'") }
        }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'plan-ranks-the-routes-and-never-offers-direct-to-an-openvr-only-game' -Failures $failures.ToArray()

    # 24. --auto: a game that closes right away gets the swap undone at once and the next route tried; with none left it fails with a clear message
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $dir = Join-Path $tempRoot 'case24-closes-at-once'
        $null = New-Item -ItemType Directory -Path $dir -Force
        $gameExe = Join-Path $dir 'G.exe'; $dllPath = Join-Path $dir 'openvr_api.dll'
        Copy-Item -LiteralPath $srcExe -Destination $gameExe          # hostname.exe prints and exits at once
        Copy-Item -LiteralPath $srcVersionDll -Destination $dllPath
        $before = Get-FileSha256 $dllPath
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $res = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--auto', '--wait', ('"{0}"' -f $gameExe))
        $watch.Stop()
        if ($res.ExitCode -ne 1) { $failures.Add("exited $($res.ExitCode), expected 1") }
        if ($res.StdErr -notmatch 'closed right away') { $failures.Add("no 'closed right away' message: $($res.StdErr)") }
        if ((Get-FileSha256 $dllPath) -ne $before) { $failures.Add('the DLL was not put back at once') }
        if (@(Get-ChildItem -LiteralPath $dir -Force | Where-Object { $_.Name -like '*.vdxr-*' }).Count -gt 0) { $failures.Add('files left behind') }
        if ($watch.Elapsed.TotalSeconds -gt 45) { $failures.Add("took $([int]$watch.Elapsed.TotalSeconds) s, expected well under 45") }
        if ($vdInstalled) {
            # Two routes: the Oculus one fails, the launcher says so, moves to OpenComposite, which also fails.
            $dir2 = Join-Path $tempRoot 'case24-two-routes'
            $null = New-Item -ItemType Directory -Path $dir2 -Force
            $gameExe2 = Join-Path $dir2 'G.exe'; $dll2 = Join-Path $dir2 'openvr_api.dll'
            Copy-Item -LiteralPath $srcExe -Destination $gameExe2
            Copy-Item -LiteralPath $srcVersionDll -Destination $dll2
            Copy-Item -LiteralPath $srcVersionDll -Destination (Join-Path $dir2 'OVRPlugin.dll')
            $before2 = Get-FileSha256 $dll2
            $res2 = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--auto', '--wait', ('"{0}"' -f $gameExe2))
            if ($res2.ExitCode -ne 1) { $failures.Add("two routes: exited $($res2.ExitCode), expected 1") }
            if ($res2.StdErr -notmatch "Oculus runtime\. Trying OpenComposite") { $failures.Add("two routes: no switch message: $($res2.StdErr)") }
            if ($res2.StdErr -notmatch 'every way the launcher has') { $failures.Add("two routes: no final message: $($res2.StdErr)") }
            if ((Get-FileSha256 $dll2) -ne $before2) { $failures.Add('two routes: the DLL was not put back') }
        }
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'auto-launch-retries-the-next-route-and-restores-when-a-game-closes-at-once' -Failures $failures.ToArray()

    # Restore must wait for a short-lived process, even when anti-cheat appeared after the swap.
    $failures = New-Object 'System.Collections.Generic.List[string]'
    $holder = $null
    try {
        $dir = Join-Path $tempRoot 'restore-grace'
        $null = New-Item -ItemType Directory -Path $dir
        $gameExe = Join-Path $dir 'G.exe'
        $dllPath = Join-Path $dir 'openvr_api.dll'
        Copy-Item -LiteralPath $srcExe -Destination $gameExe
        Copy-Item -LiteralPath $srcVersionDll -Destination $dllPath
        $q = '"{0}"' -f $gameExe
        $swap = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch','--oc',$q)
        if ($swap.ExitCode -ne 0 -or (Get-FileSha256 $dllPath) -ne $bundledOcHash) { throw 'fixture did not swap' }
        $null = New-Item -ItemType Directory -Path (Join-Path $dir 'EasyAntiCheat')
        $stub = Join-Path $dir 'Stub.exe'
        Copy-Item -LiteralPath (Join-Path $sysDir 'cmd.exe') -Destination $stub
        $holder = Start-Process -FilePath $stub -ArgumentList '/d /c powershell.exe -NoProfile -Command Start-Sleep -Seconds 2' -WindowStyle Hidden -PassThru
        Start-Sleep -Milliseconds 250
        if ($holder.HasExited) { throw 'stub exited too early' }
        $r = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--restore',$q)
        if ($r.ExitCode -ne 0 -or -not $holder.HasExited) { $failures.Add("restore did not wait for exit: $($r.StdErr)") }
        if ((Get-FileSha256 $dllPath) -ne $origDllHash -or (Test-Path ($dllPath + '.vdxr-bak'))) { $failures.Add('original not restored') }
    } catch {
        $failures.Add($_.Exception.Message)
    } finally {
        if ($holder) { $null = $holder.WaitForExit(10000) }
    }
    Write-CaseResult -Name 'restore-waits-for-stub-even-after-new-anticheat-marker' -Failures $failures.ToArray()

    # 25. Recovery journal: a swap writes one, a tampered backup is never put back, a normal restore removes it
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $dir = Join-Path $tempRoot 'case25-journal'
        $null = New-Item -ItemType Directory -Path $dir -Force
        $gameExe = Join-Path $dir 'G.exe'; $dllPath = Join-Path $dir 'openvr_api.dll'; $bakPath = "$dllPath.vdxr-bak"
        Copy-Item -LiteralPath $srcExe -Destination $gameExe
        Copy-Item -LiteralPath $srcVersionDll -Destination $dllPath
        $q = '"{0}"' -f $gameExe
        $stateDir = Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'VdxrLauncher\state'
        $mine = { @(Get-ChildItem -LiteralPath $stateDir -Filter '*.pending' -ErrorAction SilentlyContinue | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -like "*case25-journal*" }) }

        $null = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', $q) -WaitAfterSeconds 1
        if (@(& $mine).Count -ne 1) { $failures.Add('no recovery journal after the swap') }
        $swapped = Get-FileSha256 $dllPath
        Add-TrailingByte $bakPath                                   # someone changed the backup
        $r = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--restore', $q)
        if ($r.ExitCode -ne 1) { $failures.Add("tampered backup: restore exited $($r.ExitCode), expected 1") }
        if ((Get-FileSha256 $dllPath) -ne $swapped) { $failures.Add('tampered backup was put in the game') }
        if (-not (Test-Path -LiteralPath $bakPath)) { $failures.Add('tampered backup was deleted instead of kept for review') }
        if (@(& $mine).Count -ne 1) { $failures.Add('journal was dropped although the restore failed') }

        # The failed recovery must reach the caller instead of becoming a generic launch error.
        $r = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--auto', '--oc', $q)
        if ($r.ExitCode -ne 1 -or $r.StdErr -notmatch 'saved copy' -or $r.StdErr -match 'Trying ') {
            $failures.Add("recovery failure was swallowed: $($r.StdErr)")
        }

        # a clean swap and restore on a second game removes its journal
        $dir2 = Join-Path $tempRoot 'case25-journal-clean'
        $null = New-Item -ItemType Directory -Path $dir2 -Force
        $g2 = Join-Path $dir2 'G.exe'; $d2 = Join-Path $dir2 'openvr_api.dll'
        Copy-Item -LiteralPath $srcExe -Destination $g2; Copy-Item -LiteralPath $srcVersionDll -Destination $d2
        $orig2 = Get-FileSha256 $d2
        $null = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', ('"{0}"' -f $g2)) -WaitAfterSeconds 1
        $r2 = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--restore', ('"{0}"' -f $g2))
        if ($r2.ExitCode -ne 0 -or (Get-FileSha256 $d2) -ne $orig2) { $failures.Add('clean restore failed') }
        $left = @(Get-ChildItem -LiteralPath $stateDir -Filter '*.pending' -ErrorAction SilentlyContinue | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -like "*case25-journal-clean*" })
        if ($left.Count -ne 0) { $failures.Add('journal left behind after a clean restore') }
        # A removed DLL is not a live replacement. Its absence must not strand the journal.
        $again = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', ('"{0}"' -f $g2))
        $removed = Join-Path $dir2 'openvr_api.dll'
        if ($again.ExitCode -ne 0 -or (Get-FileSha256 $removed) -ne $bundledOcHash) { throw 'missing-DLL fixture failed' }
        Remove-Item -LiteralPath $removed
        $restore = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--restore', ('"{0}"' -f $g2))
        if ($restore.ExitCode -ne 0 -or @(& $mine | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -like "*case25-journal-clean*" }).Count) {
            $failures.Add('removed DLL stranded its journal')
        }
        & $mine | Remove-Item -Force -ErrorAction SilentlyContinue   # test's own leftover
    } catch {
        $failures.Add($_.Exception.Message)
    }
    Write-CaseResult -Name 'recovery-journal-is-written-verified-and-removed-and-a-tampered-backup-is-never-restored' -Failures $failures.ToArray()
    # 26. EAC's own game starter counts as anti-cheat
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $dir = Join-Path $tempRoot 'case26-start-protected'
        $null = New-Item -ItemType Directory -Path $dir -Force
        $gameExe = Join-Path $dir 'G.exe'; $dllPath = Join-Path $dir 'openvr_api.dll'
        Copy-Item -LiteralPath $srcExe -Destination $gameExe
        Copy-Item -LiteralPath $srcExe -Destination (Join-Path $dir 'start_protected_game.exe')
        Copy-Item -LiteralPath $srcVersionDll -Destination $dllPath
        $r = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', ('"{0}"' -f $gameExe))
        if ($r.ExitCode -ne 1 -or $r.StdErr -notmatch 'Anti-cheat detected') { $failures.Add("not blocked: $($r.ExitCode) $($r.StdErr)") }
        if ((Get-FileSha256 $dllPath) -ne $origDllHash) { $failures.Add('DLL changed') }
    } catch { $failures.Add($_.Exception.Message) }
    Write-CaseResult -Name 'start-protected-game-counts-as-anticheat' -Failures $failures.ToArray()

    # 27. A folder that cannot be read cannot be checked for anti-cheat: say so, change nothing
    $failures = New-Object 'System.Collections.Generic.List[string]'
    $dir = Join-Path $tempRoot 'case27-unreadable'; $locked = Join-Path $dir 'locked'
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    try {
        $null = New-Item -ItemType Directory -Path $locked -Force
        $gameExe = Join-Path $dir 'G.exe'; $dllPath = Join-Path $dir 'openvr_api.dll'
        Copy-Item -LiteralPath $srcExe -Destination $gameExe
        Copy-Item -LiteralPath $srcVersionDll -Destination $dllPath
        $null = & icacls $locked /deny "${me}:(RD)"
        $r = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', ('"{0}"' -f $gameExe))
        if ($r.ExitCode -ne 1 -or $r.StdErr -notmatch 'could not be checked for anti-cheat') { $failures.Add("unclear result: $($r.ExitCode) $($r.StdErr)") }
        if ((Get-FileSha256 $dllPath) -ne $origDllHash) { $failures.Add('DLL changed') }
    } catch { $failures.Add($_.Exception.Message) }
    finally { $null = & icacls $locked /remove:d $me }
    Write-CaseResult -Name 'unreadable-folder-is-left-alone-with-a-clear-message' -Failures $failures.ToArray()

    # 28. A damaged recovery record: blocks while a saved original exists, is set aside when there is nothing to undo
    $failures = New-Object 'System.Collections.Generic.List[string]'
    $rec = $null
    try {
        $dir = Join-Path $tempRoot 'case28-damaged'
        $null = New-Item -ItemType Directory -Path $dir -Force
        $gameExe = Join-Path $dir 'G.exe'; $dllPath = Join-Path $dir 'openvr_api.dll'; $bakPath = "$dllPath.vdxr-bak"
        Copy-Item -LiteralPath $srcExe -Destination $gameExe
        Copy-Item -LiteralPath $srcVersionDll -Destination $dllPath
        $q = '"{0}"' -f $gameExe
        $stateDir = Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'VdxrLauncher\state'
        $null = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', $q) -WaitAfterSeconds 1
        $rec = @(Get-ChildItem -LiteralPath $stateDir -Filter '*.pending' | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -like '*case28-damaged*' })[0].FullName
        $swapped = Get-FileSha256 $dllPath
        foreach ($bad in 'not json', '{}') {
            [System.IO.File]::WriteAllText($rec, $bad)
            $r = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--restore', $q)
            if ($r.ExitCode -ne 1 -or $r.StdErr -notmatch 'vdxr-bak') { $failures.Add("'$bad' with a backup: $($r.ExitCode) $($r.StdErr)") }
            if ((Get-FileSha256 $dllPath) -ne $swapped -or -not (Test-Path -LiteralPath $bakPath)) { $failures.Add("'$bad': files changed") }
        }
        Move-Item -LiteralPath $bakPath -Destination $dllPath -Force   # the user put the original back by hand
        $r = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--restore', $q)
        if ($r.ExitCode -ne 0) { $failures.Add("nothing to undo, still refused: $($r.StdErr)") }
        if (-not (Test-Path -LiteralPath "$rec.bad")) { $failures.Add('damaged record was not kept aside') }
    } catch { $failures.Add($_.Exception.Message) }
    finally { if ($rec) { Remove-Item -LiteralPath $rec, "$rec.bad" -Force -ErrorAction SilentlyContinue } }   # never leave a damaged record behind
    Write-CaseResult -Name 'damaged-recovery-record' -Failures $failures.ToArray()
    # 29. A game whose plugin needs something our openvr_api.dll does not export is refused before any file changes
    $failures = New-Object 'System.Collections.Generic.List[string]'
    try {
        $dir = Join-Path $tempRoot 'case29-missing-export'
        $null = New-Item -ItemType Directory -Path $dir -Force
        $gameExe = Join-Path $dir 'G.exe'; $dllPath = Join-Path $dir 'openvr_api.dll'
        Copy-Item -LiteralPath $srcExe -Destination $gameExe
        Copy-Item -LiteralPath $srcVersionDll -Destination $dllPath
        # A "plugin": a system DLL with one of its imported DLL names rewritten to openvr_api.dll.
        $bytes = [System.IO.File]::ReadAllBytes($srcVersionDll)
        $at = [System.Text.Encoding]::GetEncoding(28591).GetString($bytes).IndexOf('api-ms-win-core-')
        if ($at -lt 0) { throw 'fixture: no import name to rewrite' }
        $name = [System.Text.Encoding]::ASCII.GetBytes("openvr_api.dll`0")
        [Array]::Copy($name, 0, $bytes, $at, $name.Length)
        [System.IO.File]::WriteAllBytes((Join-Path $dir 'Plugin.dll'), $bytes)
        $r = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--oc', ('"{0}"' -f $gameExe))
        if ($r.ExitCode -ne 1 -or $r.StdErr -notmatch 'Plugin\.dll needs') { $failures.Add("not refused: $($r.ExitCode) $($r.StdErr)") }
        if ((Get-FileSha256 $dllPath) -ne $origDllHash -or (Test-Path ($dllPath + '.vdxr-bak'))) { $failures.Add('files changed') }
        $r = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--launch', '--auto', ('"{0}"' -f $gameExe))
        if ($r.ExitCode -ne 1 -or $r.StdErr -notmatch 'Last error: Plugin\.dll needs') { $failures.Add("auto launch lost the reason: $($r.StdErr)") }
    } catch { $failures.Add($_.Exception.Message) }
    Write-CaseResult -Name 'plugin-needing-a-missing-export-is-refused-untouched' -Failures $failures.ToArray()

    # 30. A per-game route choice goes first, only if the game can use it, and can be cleared
    $failures = New-Object 'System.Collections.Generic.List[string]'
    $q = $null
    try {
        $dir = Join-Path $tempRoot 'case30-route-choice'
        $null = New-Item -ItemType Directory -Path $dir -Force
        $gameExe = Join-Path $dir 'G.exe'; $q = '"{0}"' -f $gameExe
        Copy-Item -LiteralPath $srcExe -Destination $gameExe
        Copy-Item -LiteralPath $srcVersionDll -Destination (Join-Path $dir 'openvr_api.dll')
        Copy-Item -LiteralPath $srcVersionDll -Destination (Join-Path $dir 'openxr_loader.dll')
        $plan = { (Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--plan', $q)).StdOut.Trim() }
        if ((& $plan) -ne 'direct') { $failures.Add("default plan: $(& $plan)") }
        $r = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--set-route', $q, 'opencomposite')
        if ($r.ExitCode -ne 0 -or (& $plan) -ne 'opencomposite,direct') { $failures.Add("choice ignored: $($r.ExitCode) $(& $plan) $($r.StdErr)") }
        $r = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--set-route', $q, 'oculus')
        if ($r.ExitCode -ne 1) { $failures.Add('accepted a route this game cannot use') }
        $r = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--set-route', $q, 'auto')
        if ($r.ExitCode -ne 0 -or (& $plan) -ne 'direct') { $failures.Add("not cleared: $(& $plan)") }
        # an OpenVR-only game is never offered a plain start, which would open SteamVR
        Remove-Item -LiteralPath (Join-Path $dir 'openxr_loader.dll')
        $r = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--set-route', $q, 'direct')
        if ($r.ExitCode -ne 1) { $failures.Add('allowed a plain start for an OpenVR-only game') }
    } catch { $failures.Add($_.Exception.Message) }
    finally { if ($q) { $null = Invoke-Launcher -ExePath $exeFullPath -CliArgs @('--set-route', $q, 'auto') } }
    Write-CaseResult -Name 'per-game-route-choice' -Failures $failures.ToArray()
} finally {
    foreach ($junction in $createdJunctions) {
        if (Test-Path -LiteralPath $junction) {
            try {
                [System.IO.Directory]::Delete($junction, $false)
            } catch {
                # Ignore cleanup error on individual junction
            }
        }
    }
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($script:FailedCount -gt 0) {
    exit 1
}
exit 0
