<#
  Dev loop for the DNY phone (logcat-suppressed).

  This Honor does not reliably put the engine's "Dart VM service is
  listening" line into logcat, so plain `flutter run` installs the APK
  and then waits forever: no attach, no hot reload keys. Debug builds
  log their own VM service URI into arch.log instead, which is the
  reliable path (see .claude/skills/flutter-device-run).

  Usage, in a terminal that will stay open (it needs the keyboard):

    pwsh -File tool\dev-run.ps1                 # attach to a running app
    pwsh -File tool\dev-run.ps1 -Build          # arm64 build, install, launch, attach
    pwsh -File tool\dev-run.ps1 -Build -NoAttach  # just build + install + launch

  Exit codes: 1 no device / wrong device, 2 build failed, 3 APK has no
  Rust engine, 4 no VM service URI in the log.
#>
param(
  [switch]$Build,
  [switch]$Install,
  [switch]$NoAttach,
  [switch]$Restart,      # force a relaunch before attaching (stale VM service)
  [switch]$Fast          # skip the Rust gate (only when Rust is untouched and you know it)
)

$ErrorActionPreference = 'Stop'

$adb      = "C:\Users\Skrol\AppData\Local\Android\Sdk\platform-tools\adb.exe"
$flutter  = "C:/src/flutter/bin/flutter.bat"
$repo     = Split-Path -Parent $PSScriptRoot
$apk      = Join-Path $repo 'build\app\outputs\flutter-apk\app-debug.apk'
$pkg      = 'com.archstudios.arch_player'
$activity = "$pkg/.MainActivity"

function Say($msg) { Write-Host "== $msg" -ForegroundColor Cyan }
function Fail($msg, $code) { Write-Host "!! $msg" -ForegroundColor Red; exit $code }

# --- 1. the right phone, never blind (the TV sits on the same LAN) ---
# @() matters: a single match unrolls to a string, and indexing a string
# returns its first character ("A" instead of the serial).
$devices = @(& $adb devices | Select-String "^\S+\s+device$" | ForEach-Object { ($_.ToString() -split "\s+")[0] })
if ($devices.Count -eq 0) { Fail "no device attached (adb devices is empty)" 1 }
if ($devices.Count -gt 1) { Fail "more than one device attached: $($devices -join ', ') - unplug the TV" 1 }
$device = $devices[0]

$model = (& $adb shell getprop ro.product.model) -join ''
if ($model -notmatch 'DNY') { Fail "attached device is '$model', not the DNY phone - refusing to install" 1 }
Say "device $device ($model)"

if ($Build) {
  # --- 2. arm64-only: a fat debug build makes Cargokit try i686 and burn ~12 min ---
  Say "building debug arm64 (this is the long part)"
  $env:JAVA_HOME = "C:/tools/jdk-17.0.20.1+1"
  Push-Location $repo
  & $flutter build apk --debug --target-platform android-arm64
  $buildExit = $LASTEXITCODE
  Pop-Location
  if ($buildExit -ne 0) { Fail "flutter build failed (exit $buildExit)" 2 }

  # --- 3. gate the APK: Cargokit swallows native failures and ships no engine ---
  if (-not $Fast) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead($apk)
    $rust = $zip.Entries | Where-Object { $_.FullName -like 'lib/arm64-v8a/librust*' }
    $zip.Dispose()
    if (-not $rust) { Fail "APK has no librust_lib_arch_player.so - the engine would be dead on device" 3 }
    Say "APK gate: $($rust[0].FullName)"
  }

  Say "installing"
  & $adb install -r $apk
  if ($LASTEXITCODE -ne 0) { Fail "adb install failed" 4 }
  $Install = $true
}

if ($Install) {
  if (-not (Test-Path $apk)) { Fail "no APK at $apk - run with -Build first" 2 }
  if (-not $Build) {
    Say "installing the existing APK"
    & $adb install -r $apk
    if ($LASTEXITCODE -ne 0) { Fail "adb install failed" 4 }
  }
  # a fresh process is the only way to be sure new code is loaded
  Say "launching"
  & $adb shell am force-stop $pkg
  Start-Sleep -Milliseconds 500
  & $adb shell am start -n $activity | Out-Null
  Start-Sleep -Seconds 4
}

# --- 4. the URI the app logged for itself ---
#
# A URI can be older than the process it came from: the app stays
# alive across a doze or a re-launch, its Dart VM service closes, and
# the log keeps the dead one. Attaching to a dead URI sits on
# "Connecting to the VM Service" forever, which reads as a hang. So
# the age is checked, and an old one means relaunch instead of guess.
$staleAfter = [TimeSpan]::FromMinutes(8)

function Read-VMUri {
  $raw = (& $adb shell run-as $pkg cat app_flutter/arch.log) 2>$null
  $line = $raw | Select-String 'vm service:' | Select-Object -Last 1
  if (-not $line) { return $null }
  $m = [regex]::Match($line.ToString(), 'http://[0-9.]+:\d+/[^/\s]+/')
  if (-not $m.Success) { return $null }
  $stamp = [regex]::Match($line.ToString(), '^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})')
  $age = [TimeSpan]::MaxValue
  if ($stamp.Success) {
    $t = [datetime]::MinValue
    if ([datetime]::TryParseExact($stamp.Groups[1].Value, 'yyyy-MM-ddTHH:mm:ss',
        [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$t)) {
      $age = [datetime]::Now - $t
    }
  }
  return [pscustomobject]@{ Uri = $m.Value; Age = $age }
}

Say "reading the VM service URI from arch.log"
$found = $null
for ($i = 0; $i -lt 15; $i++) {
  $found = Read-VMUri
  if ($found -and $found.Age -lt $staleAfter) { break }
  if (-not $Restart -and $found) { Say "newest URI is $([int]$found.Age.TotalMinutes) min old - stale, relaunching"; $Restart = $true }
  if ($Restart) {
    & $adb shell am force-stop $pkg
    Start-Sleep -Milliseconds 600
    & $adb shell am start -n $activity | Out-Null
    $Restart = $false
  }
  Start-Sleep -Seconds 2
}
if (-not $found) {
  Fail "no VM service URI in arch.log - is this a debug build? (run with -Build once)" 4
}
$uri = $found.Uri
Say "uri $uri ($([int]$found.Age.TotalSeconds)s old)"

if ($NoAttach) { Write-Host "`nAttach with:`n  $flutter attach -d $device --debug-url=$uri`n"; exit 0 }

# --- 5. attach: the tool owns the port forwards and DDS ---
Say "attaching - wait for 'Flutter run key commands', then r / R"
Write-Host ""
& $flutter attach -d $device "--debug-url=$uri"
