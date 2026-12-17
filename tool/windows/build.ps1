# Windows x64 app logs, serial console and translation collaboration. Run from PowerShell on Windows with Flutter + VS2022.
# Restores pubspec.yaml even if compilation fails; macOS's asset set is untouched.
[CmdletBinding()]
param([switch]$SkipSmokeTest)
$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') { throw 'Run this script on Windows.' }
$root = (Resolve-Path "$PSScriptRoot/../..").Path
$serialAssets = @('assets/device_log/index.html', 'tool/device_log_bridge.py')
foreach ($relative in $serialAssets) {
    if (!(Test-Path -LiteralPath "$root/$relative" -PathType Leaf)) {
        throw "Missing serial source: $relative. Include the serial files in the checkout or source ZIP."
    }
}
Push-Location $root
$manifest = Join-Path $root 'pubspec.yaml'
$original = [IO.File]::ReadAllBytes($manifest)
try {
    $text = [IO.File]::ReadAllText($manifest)
    $text = $text -replace '(?m)^\s*- (assets/packaging/[^\r\n]+|tool/export_translation_xlsx.py|tool/translation_edit/[^\r\n]+)\r?\n', ''
    [IO.File]::WriteAllText($manifest, $text, [Text.UTF8Encoding]::new($false))
    flutter pub get
    if ($LASTEXITCODE -ne 0) { throw 'flutter pub get failed' }
    flutter build windows --release --dart-define=WORKSPACE_TOOLS_DISABLED=true
    if ($LASTEXITCODE -ne 0) { throw 'Windows compilation failed' }
} finally {
    [IO.File]::WriteAllBytes($manifest, $original)
    Pop-Location
}

$release = Join-Path $root 'build/windows/x64/runner/Release'
foreach ($relative in $serialAssets) {
    $asset = "$release/data/flutter_assets/$relative"
    if (!(Test-Path -LiteralPath $asset -PathType Leaf) -or
        (Get-FileHash -LiteralPath $asset).Hash -ne (Get-FileHash -LiteralPath "$root/$relative").Hash) {
        throw "Missing or stale serial asset: $relative"
    }
}
$prereqs = Join-Path $root 'build/windows/prerequisites'
New-Item -ItemType Directory -Force $prereqs | Out-Null

function Get-MicrosoftInstaller($Url, $Path, $MinimumSize) {
    Invoke-WebRequest -Uri $Url -OutFile $Path
    $sig = Get-AuthenticodeSignature $Path
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        throw "Invalid Microsoft signature: $Path"
    }
    if ((Get-Item $Path).Length -lt $MinimumSize) { throw "Unexpected installer size: $Path" }
}
Get-MicrosoftInstaller 'https://aka.ms/vs/17/release/vc_redist.x64.exe' "$prereqs/vc_redist.x64.exe" 1000000
# Official Evergreen Standalone x64 link, not the small online bootstrapper.
Get-MicrosoftInstaller 'https://go.microsoft.com/fwlink/p/?LinkId=2124701' "$prereqs/MicrosoftEdgeWebView2RuntimeInstallerX64.exe" 50000000

# Bundle the matching VS redistributable CRT next to the EXE, including portable ZIP.
# Never copy the CI host's System32 DLLs. Refresh these files on every release.
$cache = Get-Content "$root/build/windows/x64/CMakeCache.txt"
$vsLine = $cache | Where-Object { $_ -match '^CMAKE_GENERATOR_INSTANCE:INTERNAL=' } | Select-Object -First 1
if (!$vsLine) { throw 'Cannot locate the Visual Studio instance used by CMake.' }
$vs = ($vsLine -split '=', 2)[1]
$crt = Get-ChildItem "$vs/VC/Redist/MSVC/*/x64/Microsoft.VC*.CRT" -Directory |
    Sort-Object { [version][Diagnostics.FileVersionInfo]::GetVersionInfo("$($_.FullName)/msvcp140.dll").FileVersion.Split(' ')[0] } -Descending | Select-Object -First 1
if (!$crt) { throw 'Visual Studio x64 redistributable CRT is missing.' }
$compilerInfo = Get-ChildItem "$root/build/windows/x64/CMakeFiles/*/CMakeCXXCompiler.cmake" |
    Select-Object -First 1
if (!$compilerInfo) { throw 'Cannot verify the compiler version.' }
$compilerText = Get-Content $compilerInfo.FullName -Raw
if ($compilerText -notmatch 'set\(CMAKE_CXX_COMPILER_VERSION "([0-9.]+)"\)') {
    throw 'Missing compiler version in CMake metadata.'
}
$toolVersion = [version]$Matches[1]
# cl.exe 19.xx corresponds to VC Runtime 14.xx. Compiler/CRT patch numbers
# are not identical. Select the newest CRT from this VS instance, validate
# the toolset family here, and use the exact shipped CRT version in Setup.
$minimum = [version]::new(14, $toolVersion.Minor, 0, 0)
$crtVersion = [version][Diagnostics.FileVersionInfo]::GetVersionInfo("$crt/msvcp140.dll").FileVersion.Split(' ')[0]
if ($crtVersion -lt $minimum) { throw "CRT $crtVersion is older than compiler requirement $minimum" }
$redistVersion = [version][Diagnostics.FileVersionInfo]::GetVersionInfo("$prereqs/vc_redist.x64.exe").FileVersion.Split(' ')[0]
if ($redistVersion -lt $crtVersion) { throw "Bundled VC installer is too old: $redistVersion" }
Copy-Item "$crt/*.dll" $release -Force
foreach ($name in @('msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll')) {
    if (!(Test-Path "$release/$name")) { throw "Missing $name" }
}
foreach ($relative in @('assets/packaging', 'tool/export_translation_xlsx.py', 'tool/translation_edit')) {
    if (Test-Path "$release/data/flutter_assets/$relative") { throw "Unexpected full-feature asset: $relative" }
}
if (!(Test-Path "$release/data/flutter_assets/assets/translation/maintenance.html")) { throw 'Missing collaboration editor asset' }
$revision = if (Test-Path "$root/.git") { git -C $root rev-parse HEAD } else { 'source-archive' }
$metadata = [ordered]@{
    mode = 'windows-logs-collaboration'; commit = $revision
    minimumVcRuntime = "$minimum"; bundledCrt = "$crtVersion"
    vcInstaller = "$redistVersion"; builtAt = (Get-Date).ToString('o')
    files = @(Get-ChildItem $prereqs -File | ForEach-Object {
        @{ name=$_.Name; sha256=(Get-FileHash $_.FullName -Algorithm SHA256).Hash }
    })
}
$metadata | ConvertTo-Json -Depth 5 | Set-Content "$release/windows-build.json" -Encoding utf8
# Inno reads the actual shipped runtime version, not a manually maintained minimum.
"#define RequiredVcVersion `"$crtVersion`"" | Set-Content "$prereqs/versions.iss" -Encoding ascii

if (!$SkipSmokeTest) {
    $startedAt = Get-Date
    $process = Start-Process "$release/FlutterAppConsole.exe" -WorkingDirectory $release -PassThru
    try {
        Start-Sleep -Seconds 20
        $process.Refresh()
        if ($process.HasExited) { throw "Startup smoke test failed: exit $($process.ExitCode)" }
        if (!$process.Responding) { throw 'Startup smoke test: window is not responding' }
        $logs = Get-ChildItem "$env:APPDATA/FlutterAppConsole/console_logs/*.jsonl" |
            Where-Object { $_.LastWriteTime -ge $startedAt } |
            Sort-Object LastWriteTime -Descending
        $marker = "pid=$($process.Id)"
        $session = $logs | Where-Object {
            Select-String -LiteralPath $_.FullName -SimpleMatch -Quiet -Encoding utf8 -Pattern ('"data":"' + $marker + '"')
        } | Select-Object -First 1
        if (!$session) { throw 'Startup smoke test: no serial page acknowledgement for this process.' }
        $entries = Get-Content -LiteralPath $session.FullName -Encoding utf8 | ForEach-Object { $_ | ConvertFrom-Json }
        if (!($entries | Where-Object { $_.module -eq 'device-log' -and $_.message -eq 'serial-ui-ready' -and $_.data -eq $marker })) {
            throw 'Startup smoke test: serial page did not initialize.'
        }
        if (!($entries | Where-Object { $_.module -eq 'viewer' -and $_.message -eq '日志页面加载完成' })) {
            throw 'Startup smoke test: log viewer JavaScript did not initialize; inspect console_logs.'
        }
    } finally {
        if (!$process.HasExited) {
            $process.CloseMainWindow() | Out-Null
            if (!$process.WaitForExit(5000)) { Stop-Process -Id $process.Id -Force }
        }
    }
}

# Portable is explicitly supplied with offline setup; it is not dependency-free.
if (Test-Path "$release/prerequisites") { Remove-Item "$release/prerequisites" -Recurse -Force }
Copy-Item $prereqs "$release/prerequisites" -Recurse -Force
Copy-Item "$PSScriptRoot/INSTALL_RUNTIME.cmd" "$release/INSTALL_RUNTIME.cmd" -Force
New-Item -ItemType Directory -Force "$root/build/windows/dist" | Out-Null
Compress-Archive -Path "$release/*" -DestinationPath "$root/build/windows/dist/FlutterAppConsole-windows-x64-portable.zip" -Force
# Setup embeds prerequisites separately, so don't install duplicate installers in {app}.
iscc "$root/windows/packaging/inno.iss"
if ($LASTEXITCODE -ne 0) { throw 'Inno Setup failed' }
Copy-Item "$root/build/windows/installer/FlutterAppConsole-windows-x64-setup.exe" "$root/build/windows/dist/" -Force
