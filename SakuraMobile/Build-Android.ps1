[CmdletBinding()]
param([string]$Flutter = 'flutter')

$ErrorActionPreference = 'Stop'
$localSdk = Join-Path $env:LOCALAPPDATA 'SakuraMobileSDK'
if ($Flutter -eq 'flutter' -and !(Get-Command flutter -ErrorAction SilentlyContinue)) {
    $Flutter = Join-Path $localSdk 'flutter/bin/flutter.bat'
}
if (!$env:ANDROID_HOME -and (Test-Path "$localSdk/android/platforms")) {
    $env:ANDROID_HOME = Join-Path $localSdk 'android'
}
Push-Location $PSScriptRoot
try {
    & $Flutter --no-version-check analyze
    if ($LASTEXITCODE) { throw 'Flutter analysis failed.' }
    & $Flutter --no-version-check build apk --split-per-abi --target-platform android-arm64
    if ($LASTEXITCODE) { throw 'Android APK build failed.' }
} finally {
    Pop-Location
}
