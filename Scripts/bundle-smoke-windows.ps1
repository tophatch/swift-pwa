<#
.SYNOPSIS
  Bundle a fresh `swift-pwa init` app for Windows through the CLI, move the
  bundle away from the build, and check it starts (#239).

.DESCRIPTION
  The Windows counterpart of CI's bundle-smoke jobs. Nothing else in CI runs
  `swift-pwa build --target windows`, and two faults shipped through that gap:
  the headless catalog dump every build runs couldn't find the WebView2 / WIL
  headers under Swift 6.4 (no Windows build could complete at all), and an app
  declaring native_library_dirs crashed SwiftPM (#238).

  The release bundles are launched with SWIFT_PWA_DESCRIBE, which loads the
  exe from its bundle folder, runs the app's `configure`, writes the command
  catalog and exits before any window. That catches a bundle that can't load
  (a missing DLL), can't find what it staged, or whose build broke, and it
  needs no desktop. With -Drive, a debug folder bundle (debug, so the driver
  is compiled in) is also launched for real and driven, as the macOS and
  Linux jobs drive theirs: that is what reaches WebView2 and the page.
  WebView2 won't create a controller without an interactive desktop, so
  -Drive fails over SSH (session 0); a hosted runner has one (#277).

  A header check - `dumpbin /headers` has to read the exe (#276) - one that
  it carries the Common Controls v6 manifest, and two launches:

    folder-control   the folder bundle with PATH as it is. Has to pass, or
                     the portable launch proves nothing.
    folder-portable  the same with only Windows on PATH, as on a user's
                     machine with no Swift toolchain: the bundle has to carry
                     the Swift runtime itself. Without it, this died
                     "FoundationNetworking.dll was not found".

  and, with -Drive, one driven launch:

    folder-driven    the debug folder bundle with SWIFT_PWA_DRIVE=0: it has to
                     announce a driver port, `typeof __SWIFT_PWA__` has to be
                     "object" (bridge.js found and injected into a live page),
                     and an awaited promise has to come back.

  A GUI-subsystem exe that can't load a DLL doesn't exit - csrss shows a
  "System Error" dialog and waits for a click - so a launch that hangs lists
  the windows on screen and saves a screenshot, and a failed portable launch
  reruns a console-subsystem copy, which does exit, with the loader's status.

  The app is scaffolded against this checkout (the examples are not the
  scaffold), and the bundles are moved out of the project and its .build
  deleted before either launch, so nothing can be read from the build tree.

.PARAMETER Repo
  The swift-pwa checkout to build against. Default: this script's repo.

.PARAMETER Packages
  Directory holding the restored WebView2 + WIL NuGet packages. Default: the
  `packages` folder in -Repo.

.PARAMETER WorkDir
  Where the throwaway app is scaffolded. Wiped on each run.

.PARAMETER Configuration
  release (default: what an adopter ships) or debug.

.PARAMETER Drive
  Also build a debug folder bundle and drive it. Needs an interactive
  desktop: a hosted runner or a logged-on session, not an SSH shell.

.EXAMPLE
  powershell -File Scripts\bundle-smoke-windows.ps1 -Packages C:\src\swift-pwa\packages
#>
[CmdletBinding()]
param(
    [string]$Repo,
    [string]$Packages,
    [string]$WorkDir = "$env:TEMP\spwa-bundle-smoke",
    [ValidateSet("release", "debug")] [string]$Configuration = "release",
    [switch]$Drive
)

$ErrorActionPreference = "Stop"
if (-not $Repo) { $Repo = (Resolve-Path "$PSScriptRoot\..").Path }
if (-not $Packages) { $Packages = Join-Path $Repo "packages" }

$target = "BundleSmoke"
$appDir = Join-Path $WorkDir $target
$arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }

function Enter-BuildEnv {
    # CI loads the MSVC environment in an earlier step; a bare SSH shell hasn't.
    if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue)) {
        $bat = if ($arch -eq 'arm64') { 'vcvarsarm64.bat' } else { 'vcvars64.bat' }
        $vcvars = Get-ChildItem "C:\Program Files*\Microsoft Visual Studio" -Recurse -Filter $bat `
            -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
        if (-not $vcvars) { throw "$bat not found - install VS Build Tools (docs/windows-setup.md)." }
        cmd /c "call `"$vcvars`" >nul 2>&1 & set" | ForEach-Object {
            if ($_ -match '^([^=]+)=(.*)$') { Set-Item -Path "env:$($matches[1])" -Value $matches[2] }
        }
    }
    $wv2 = Join-Path $Packages "Microsoft.Web.WebView2\build\native"
    $wil = Join-Path $Packages "Microsoft.Windows.ImplementationLibrary\include"
    if (-not (Test-Path "$wv2\include")) { throw "WebView2 headers not at $wv2 - pass -Packages." }
    # Flags, not $env:INCLUDE / $env:LIB: Swift 6.4 passes neither on (#219).
    $script:BuildFlags = @("-Xcc", "-I$wv2\include", "-Xcc", "-I$wil", "-Xlinker", "/LIBPATH:$wv2\$arch")
}

# Remove-Item fails on a 6.4 build tree: macro-expansion file names push the
# path past MAX_PATH. `rd` with the `\\?\` prefix doesn't have that limit.
function Remove-Tree([string]$Path) {
    if (Test-Path $Path) { cmd /c "rd /s /q `"\\?\$Path`"" }
}

function Write-Utf8NoBom([string]$Path, [string]$Text) {
    # A BOM hides `// swift-tools-version:` from SwiftPM.
    [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

# Runs a native command with its output streaming, failing on its exit code
# rather than on PowerShell's reading of the first stderr line as an error.
function Invoke-Native([string]$Label, [scriptblock]$Command) {
    $ErrorActionPreference = "Continue"
    $clock = [Diagnostics.Stopwatch]::StartNew()
    & $Command 2>&1 | ForEach-Object {
        # A native stderr line arrives as an ErrorRecord; print the line.
        if ($_ -is [System.Management.Automation.ErrorRecord]) { "$($_.TargetObject)" } else { "$_" }
    } | Write-Host
    $script:Timings += , ("{0,-20} {1,7:N0} s" -f $Label, $clock.Elapsed.TotalSeconds)
    Write-Host ("-- {0}: {1:N0} s" -f $Label, $clock.Elapsed.TotalSeconds)
    if ($LASTEXITCODE -ne 0) { throw "$Label failed ($LASTEXITCODE)" }
}

# Prints, once a minute while the builds run, what the build processes are
# doing, into this same log. Runs of this job usually take ~12 minutes, and
# about a third take 30-60: in each of those SwiftPM sat on "[Pre-planning
# 1 / N]" for 15-35 minutes and then found nothing to compile. The log alone
# can't say whether it was working, waiting, or competing with something, so
# each line carries the CPU seconds and memory of the build processes,
# Defender's scanner and the free memory. A CPU total that stops growing is
# waiting; one that keeps growing is working. A separate process writing to
# the inherited console, so a run killed by its timeout still leaves the lines.
function Start-BuildSampler {
    $sampler = {
        while ($true) {
            Start-Sleep -Seconds 60
            $groups = Get-Process -ErrorAction SilentlyContinue |
                Where-Object { $_.ProcessName -match '^(swift|SWB|clang|lld|link$|BundleSmoke|MsMpEng)' } |
                Group-Object ProcessName | Sort-Object Name | ForEach-Object {
                    $cpu = ($_.Group | Measure-Object -Property CPU -Sum).Sum
                    $mb = ($_.Group | Measure-Object -Property WorkingSet64 -Sum).Sum / 1MB
                    "{0}x{1} cpu={2:N0}s ws={3:N0}MB" -f $_.Name, $_.Count, $cpu, $mb
                }
            $free = (Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB
            Write-Host ("[sample {0:HH:mm:ss}] free={1:N1}GB | {2}" -f (Get-Date), $free, ($groups -join ' | '))
        }
    }
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($sampler.ToString()))
    Start-Process powershell -NoNewWindow -PassThru `
        -ArgumentList "-NoProfile", "-EncodedCommand", $encoded
}

# Launch `$Exe` in describe mode and return a verdict. The exe is a GUI-subsystem
# binary, so PowerShell wouldn't wait for it: Start-Process -Wait does, and
# hands back the exit code. It inherits this process's environment, which is
# how PATH and SWIFT_PWA_DESCRIBE reach it.
# What is on screen while a launch hangs: every top-level window's owner and
# title (a loader or CRT dialog would show here), and a screenshot of the
# desktop, which also answers whether this machine has one to draw on.
function Save-HangEvidence([string]$Label) {
    Get-Process | Where-Object { $_.MainWindowTitle } |
        ForEach-Object { Write-Host ("  window: {0} (pid {1}): {2}" -f $_.ProcessName, $_.Id, $_.MainWindowTitle) }
    try {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
        $bitmap = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
        $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
        $graphics.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
        $shot = Join-Path $WorkDir "hang-$Label.png"
        $bitmap.Save($shot)
        Write-Host "  screenshot: $shot ($($bounds.Width)x$($bounds.Height))"
    } catch {
        Write-Host "  screenshot failed: $($_.Exception.Message)"
    }
}

function Test-Launch([string]$Label, [string]$Exe, [string]$PathValue) {
    $catalog = Join-Path $WorkDir "catalog-$Label.json"
    Remove-Item $catalog -ErrorAction SilentlyContinue
    $savedPath = $env:Path
    $env:Path = $PathValue
    $env:SWIFT_PWA_DESCRIBE = $catalog
    try {
        $process = Start-Process -FilePath $Exe -WorkingDirectory $WorkDir -PassThru -WindowStyle Hidden
        if (-not $process.WaitForExit(120000)) {
            Save-HangEvidence $Label
            $process.Kill()
            return "FAIL  $Label - still running after 120 s"
        }
        $code = $process.ExitCode
    } finally {
        $env:Path = $savedPath
        Remove-Item Env:SWIFT_PWA_DESCRIBE
    }
    # 0xC0000135: a DLL the exe imports wasn't found. 0xC0000139: one was, but
    # not the version it was linked against.
    $hex = "0x{0:X8}" -f $code
    if ($code -ne 0) { return "FAIL  $Label - exited $hex (0xC0000135 = a DLL is missing)" }
    if (-not (Test-Path $catalog)) { return "FAIL  $Label - exited 0 but wrote no catalog" }
    $names = @((Get-Content $catalog -Raw | ConvertFrom-Json) | ForEach-Object { $_.name })
    if (-not ($names | Where-Object { $_ -like "window.*" })) {
        return "FAIL  $Label - catalog has no window.* command ($($names.Count) commands)"
    }
    return "PASS  $Label - $($names.Count) commands"
}

$Timings = @()
Enter-BuildEnv
Remove-Tree $WorkDir
New-Item -ItemType Directory -Path $WorkDir | Out-Null

Write-Host "== building the CLI ==" -ForegroundColor Cyan
# Every build goes through the watchdog, which kills and retries a build whose
# planner has stalled (swiftlang/swift-build#1883) rather than letting it run
# out the job's time. See Scripts/windows-build-watchdog.ps1.
$watchdog = Join-Path $PSScriptRoot "windows-build-watchdog.ps1"

# The product only: a package-level build also builds the test targets'
# resource bundles, and swiftbuild's Touch task on one of those is racy on
# Windows (see the next-toolchain-windows job).
Push-Location $Repo
try { Invoke-Native "CLI build" { & $watchdog -- swift build --product swift-pwa @BuildFlags } } finally { Pop-Location }
$cli = Join-Path $Repo ".build\debug\swift-pwa.exe"
if (-not (Test-Path $cli)) {
    $binPath = (swift build --package-path $Repo --show-bin-path 2>$null | Select-Object -Last 1)
    $cli = Join-Path $binPath "swift-pwa.exe"
}

Write-Host "== scaffolding $target against $Repo ==" -ForegroundColor Cyan
Push-Location $WorkDir
try { Invoke-Native "init" { & $cli init $target } } finally { Pop-Location }
$manifest = Join-Path $appDir "Package.swift"
$repoForSwift = $Repo.Replace('\', '/')
$repoLeaf = Split-Path $Repo -Leaf
# A path dependency is named after its directory, so the product reference has
# to follow a checkout that isn't called swift-pwa.
Write-Utf8NoBom $manifest (([IO.File]::ReadAllText($manifest) `
    -replace '\.package\(url: "https://github\.com/tophatch/swift-pwa", from: "[^"]+"\)', ".package(path: `"$repoForSwift`")") `
    -replace 'package: "swift-pwa"', "package: `"$repoLeaf`"")
if (-not (Select-String -Path $manifest -Pattern 'package\(path:' -Quiet)) {
    throw "the scaffold's Package.swift no longer matches the rewrite - it would test the released package"
}
# The bundler looks for the NuGet packages beside or above the project. A copy,
# not a junction: the cleanup's recursive delete must not reach the originals.
New-Item -ItemType Directory "$appDir\packages" | Out-Null
foreach ($pkg in "Microsoft.Web.WebView2", "Microsoft.Windows.ImplementationLibrary") {
    Copy-Item -Recurse -Path (Join-Path $Packages $pkg) -Destination "$appDir\packages\$pkg"
}

$relocated = Join-Path $WorkDir "relocated"
New-Item -ItemType Directory $relocated | Out-Null
$sampler = Start-BuildSampler
Push-Location $appDir
try {
    Write-Host "== swift-pwa build --target windows ($Configuration) ==" -ForegroundColor Cyan
    Invoke-Native "folder bundle" {
        & $watchdog -- $cli build --target windows --configuration $Configuration --output "out\folder"
    }
    if ($Drive) {
        Write-Host "== swift-pwa build --target windows (debug, to drive) ==" -ForegroundColor Cyan
        Invoke-Native "driven bundle" {
            & $watchdog -- $cli build --target windows --configuration debug --output "out\driven"
        }
    }
} finally {
    Pop-Location
    Stop-Process -Id $sampler.Id -ErrorAction SilentlyContinue
}
Write-Host "== time per phase ==" -ForegroundColor Cyan
$Timings | ForEach-Object { Write-Host "  $_" }

# Move both artifacts out of the project, then delete its build tree, so a
# bundle that reaches back into .build fails here rather than on a user's box.
$folderExe = Get-ChildItem "$appDir\out\folder" -Recurse -Filter "$target.exe" | Select-Object -First 1
if (-not $folderExe) { throw "the folder bundle has no $target.exe under out\folder" }
Move-Item $folderExe.Directory.FullName "$relocated\folder"
if ($Drive) {
    $drivenExe = Get-ChildItem "$appDir\out\driven" -Recurse -Filter "$target.exe" | Select-Object -First 1
    if (-not $drivenExe) { throw "the debug bundle has no $target.exe under out\driven" }
    Move-Item $drivenExe.Directory.FullName "$relocated\driven"
}
Remove-Tree "$appDir\.build"
Remove-Tree "$appDir\out"
Write-Host "folder bundle: $((Get-ChildItem "$relocated\folder" | ForEach-Object Name) -join ', ')"

# Only Windows itself: every Swift, Visual Studio and user entry is gone.
$windowsOnly = @("$env:SystemRoot\System32", "$env:SystemRoot", "$env:SystemRoot\System32\Wbem") -join ';'

# Every tool that walks the whole file has to be able to read it. The resource
# edits used to leave the COFF header pointing at a symbol table they had
# dropped, and dumpbin failed with LNK1106 (#276).
function Test-PEHeaders([string]$Label, [string]$Exe) {
    $out = (& dumpbin /nologo /headers $Exe 2>&1 | Out-String)
    $lnk = ($out -split "`n" | Where-Object { $_ -match 'LNK\d+' }) -join ' '
    if ($LASTEXITCODE -eq 0 -and -not $lnk) { return "PASS $Label`: dumpbin reads the headers" }
    return "FAIL $Label`: dumpbin can't read it - $($lnk.Trim())"
}

# The Common Controls v6 manifest has to be in the exe as RT_MANIFEST #1, or
# dialog.confirm with custom labels can't reach TaskDialogIndirect.
Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices; using System.Text;
public static class ExeManifest {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr LoadLibraryExW(string path, IntPtr file, uint flags);
    [DllImport("kernel32.dll")] static extern bool FreeLibrary(IntPtr module);
    [DllImport("kernel32.dll")] static extern IntPtr FindResourceW(IntPtr module, IntPtr name, IntPtr type);
    [DllImport("kernel32.dll")] static extern IntPtr LoadResource(IntPtr module, IntPtr info);
    [DllImport("kernel32.dll")] static extern IntPtr LockResource(IntPtr data);
    [DllImport("kernel32.dll")] static extern uint SizeofResource(IntPtr module, IntPtr info);
    public static string Read(string path) {
        IntPtr module = LoadLibraryExW(path, IntPtr.Zero, 0x2 /* LOAD_LIBRARY_AS_DATAFILE */);
        if (module == IntPtr.Zero) return null;
        try {
            IntPtr info = FindResourceW(module, (IntPtr)1, (IntPtr)24);
            if (info == IntPtr.Zero) return null;
            var bytes = new byte[SizeofResource(module, info)];
            Marshal.Copy(LockResource(LoadResource(module, info)), bytes, 0, bytes.Length);
            return Encoding.UTF8.GetString(bytes);
        } finally { FreeLibrary(module); }
    }
}
"@
function Test-Manifest([string]$Label, [string]$Exe) {
    $xml = [ExeManifest]::Read($Exe)
    if ($xml -and $xml -match 'Microsoft\.Windows\.Common-Controls') { return "PASS $Label`: RT_MANIFEST #1 names Common-Controls v6" }
    return "FAIL $Label`: no Common-Controls manifest in the exe"
}

# Launch `$Exe` for real - a window, a WebView2 controller, the page - and drive
# it through the CLI, as the macOS and Linux jobs do. Without a desktop the
# app starts and announces its port, and then every page verb times out behind
# "CreateCoreWebView2Controller failed: 0x80070578" on stderr, which is why
# stderr is printed on any failure.
function Test-Drive([string]$Label, [string]$Exe) {
    $ErrorActionPreference = "Continue"
    $out = Join-Path $WorkDir "drive-$Label.out"
    $err = Join-Path $WorkDir "drive-$Label.err"
    $env:SWIFT_PWA_DRIVE = "0"
    try {
        $process = Start-Process -FilePath $Exe -WorkingDirectory $WorkDir -PassThru `
            -RedirectStandardOutput $out -RedirectStandardError $err
    } finally {
        Remove-Item Env:SWIFT_PWA_DRIVE
    }
    $verdict = $null
    try {
        $match = $null
        for ($i = 0; $i -lt 60 -and -not $match -and -not $process.HasExited; $i++) {
            Start-Sleep -Seconds 1
            $match = Get-Content $out -ErrorAction SilentlyContinue |
                Select-String 'driver listening port=(\d+) token=([0-9a-f]+)' | Select-Object -First 1
        }
        if (-not $match) {
            $state = if ($process.HasExited) { "exited 0x{0:X8}" -f $process.ExitCode } else { "still running" }
            $verdict = "FAIL  $Label - announced no driver port within 60 s ($state)"
            return $verdict
        }
        $port = $match.Matches[0].Groups[1].Value
        $token = $match.Matches[0].Groups[2].Value
        $checks = @(
            @{ Script = "typeof __SWIFT_PWA__"; Expect = "object" },
            # The delay makes at least one poll come back pending, so awaiting
            # is exercised rather than a promise that has already settled.
            @{ Script = "new Promise(r => setTimeout(() => r('awaited'), 250))"; Expect = "awaited" },
            # WebView2 completes a throwing script as if it returned null, so
            # this is the backend #351 was found on: the exception, not
            # "the page navigated".
            @{ Script = "JSON.stringify({x: notDefinedAnywhere})"; Expect = "E_EVAL_THREW.*notDefinedAnywhere"; Fails = $true },
            # The bar-region properties (#359), set from an adopted sheet in
            # bridge.js; both read empty without it. 0px: a desktop window has
            # no safe-area insets and no system bar height.
            @{ Script = "getComputedStyle(document.documentElement).getPropertyValue('--swiftpwa-bar-top-offset').trim() + '|' + getComputedStyle(document.documentElement).getPropertyValue('--swiftpwa-bar-bottom-height').trim()"; Expect = "0px\|0px" }
        )
        foreach ($check in $checks) {
            $answer = (& $cli drive eval --attach $port --token $token $check.Script 2>&1 | ForEach-Object {
                if ($_ -is [System.Management.Automation.ErrorRecord]) { "$($_.TargetObject)" } else { "$_" }
            } | Out-String).Trim()
            Write-Host "  drive eval $($check.Script) -> $answer"
            $failed = $LASTEXITCODE -ne 0
            if ($failed -ne [bool]$check.Fails -or $answer -notmatch $check.Expect) {
                $verdict = "FAIL  $Label - drive eval $($check.Script) answered '$answer'"
                return $verdict
            }
        }
        $verdict = "PASS  $Label - driven on port $port"
        return $verdict
    } finally {
        if ($verdict -notlike "PASS*") {
            Get-Content $out, $err -ErrorAction SilentlyContinue |
                Select-Object -First 40 | ForEach-Object { Write-Host "  | $_" }
            if (-not $process.HasExited) { Save-HangEvidence $Label }
        }
        if (-not $process.HasExited) { $process.Kill() }
    }
}

Write-Host "== launching each bundle headlessly (SWIFT_PWA_DESCRIBE) ==" -ForegroundColor Cyan
$results = @(
    (Test-PEHeaders "folder-pe" "$relocated\folder\$target.exe"),
    (Test-Manifest "folder-manifest" "$relocated\folder\$target.exe"),
    (Test-Launch "folder-control" "$relocated\folder\$target.exe" $env:Path),
    (Test-Launch "folder-portable" "$relocated\folder\$target.exe" $windowsOnly)
)
if ($Drive) {
    Write-Host "== launching the debug bundle and driving it ==" -ForegroundColor Cyan
    $results += Test-Drive "folder-driven" "$relocated\driven\$target.exe"
}
$results | ForEach-Object {
    Write-Host $_ -ForegroundColor $(if ($_ -like "PASS*") { "Green" } else { "Red" })
}
if ($results | Where-Object { $_ -like "FAIL*portable*" }) {
    $folderApp = "$relocated\folder\$target.exe"
    # The bundled exe is a GUI app, so whatever it prints is lost. A copy
    # switched back to the console subsystem shows it.
    $console = "$relocated\folder\$target-console.exe"
    Copy-Item $folderApp $console
    editbin /nologo /SUBSYSTEM:CONSOLE $console | Out-Null
    $savedPath = $env:Path
    $env:Path = $windowsOnly
    $env:SWIFT_PWA_DESCRIBE = Join-Path $WorkDir "catalog-console.json"
    try {
        $p = Start-Process -FilePath $console -WorkingDirectory $WorkDir -PassThru -NoNewWindow `
            -RedirectStandardOutput "$WorkDir\console.out" -RedirectStandardError "$WorkDir\console.err"
        $finished = $p.WaitForExit(60000)
        if (-not $finished) { $p.Kill() }
        Write-Host ("console copy with only Windows on PATH: {0}" -f `
            $(if ($finished) { "exited 0x{0:X8}" -f $p.ExitCode } else { "still running after 60 s" }))
    } finally {
        $env:Path = $savedPath
        Remove-Item Env:SWIFT_PWA_DESCRIBE
    }
    Get-Content "$WorkDir\console.out", "$WorkDir\console.err" -ErrorAction SilentlyContinue |
        Select-Object -First 40 | ForEach-Object { Write-Host "  | $_" }
}
if ($results | Where-Object { $_ -like "FAIL*" }) { exit 1 }
# Explicitly, because GitHub's pwsh wrapper ends with `exit $LASTEXITCODE`: a
# clean run otherwise reports the exit code of its last native command, which
# is the throw check's deliberately failing `drive eval`.
exit 0
