# Copyright 2026 NolanHo
# SPDX-License-Identifier: Apache-2.0
# Builds & installs Kagami WinUI 3 (Fluent 2 + Mica + D3D11 Zero-Copy HLSL) into %LOCALAPPDATA%\Kagami + Desktop shortcut.

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$InstallDir = Join-Path $env:LOCALAPPDATA "Kagami"

# Clean previous installation cleanly before publishing WinUI 3 unpackaged bundle
if (Test-Path $InstallDir) {
    Remove-Item -Recurse -Force $InstallDir
}

Write-Host "[kagami-win] Publishing WinUI 3 Release build (win-x64)..." -ForegroundColor Cyan
dotnet publish (Join-Path $Root "src\KagamiWin\KagamiWin.csproj") -c Release -r win-x64 -o $InstallDir
if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed with exit code $LASTEXITCODE" }

# Bundle FFmpeg 7.x shared DLLs alongside KagamiWin.exe so Desktop launch works cleanly out of the box
$wingetPkgs = Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Packages"
$ffmpegBin = Get-ChildItem -Path $wingetPkgs -Filter "avcodec-61.dll" -Recurse -ErrorAction SilentlyContinue |
    Select-Object -First 1 -ExpandProperty DirectoryName
if ($ffmpegBin) {
    Write-Host "[kagami-win] Bundling FFmpeg 7.x DLLs from $ffmpegBin ..." -ForegroundColor Cyan
    Copy-Item -Path (Join-Path $ffmpegBin "*.dll") -Destination $InstallDir -Force
} else {
    Write-Warning "[kagami-win] avcodec-61.dll not found in WinGet cache; install with: winget install Gyan.FFmpeg.Shared --version 7.1.1"
}

# Create/update Desktop shortcut with C1 Dual Optical Glass icon
$desktop = [Environment]::GetFolderPath("Desktop")
$shortcutPath = Join-Path $desktop "Kagami.lnk"
$exePath = Join-Path $InstallDir "KagamiWin.exe"
$wsh = New-Object -ComObject WScript.Shell
$sc = $wsh.CreateShortcut($shortcutPath)
$sc.TargetPath = $exePath
$sc.WorkingDirectory = $InstallDir
$sc.IconLocation = "$exePath,0"
$sc.Description = "Kagami Native Cloud App Projection Client (WinUI 3 + D3D11 Zero-Copy)"
$sc.Save()

Write-Host "[kagami-win] Installed WinUI 3 -> $exePath" -ForegroundColor Green
Write-Host "[kagami-win] Desktop shortcut -> $shortcutPath" -ForegroundColor Green
