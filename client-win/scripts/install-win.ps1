# Copyright 2026 NolanHo
# SPDX-License-Identifier: Apache-2.0
# Builds & installs Kagami for Windows 11 into %LOCALAPPDATA%\Kagami with bundled FFmpeg 7.x DLLs + Desktop shortcut.

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$InstallDir = Join-Path $env:LOCALAPPDATA "Kagami"

Write-Host "[kagami-win] Building & publishing Release build..." -ForegroundColor Cyan
dotnet publish (Join-Path $Root "src\KagamiWin\KagamiWin.csproj") -c Release -r win-x64 --no-self-contained -o $InstallDir

# Copy FFmpeg 7.x shared DLLs alongside KagamiWin.exe so Desktop/Start Menu launch works cleanly
$wingetPkgs = Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Packages"
$ffmpegBin = Get-ChildItem -Path $wingetPkgs -Filter "avcodec-61.dll" -Recurse -ErrorAction SilentlyContinue |
    Select-Object -First 1 -ExpandProperty DirectoryName
if ($ffmpegBin) {
    Write-Host "[kagami-win] Bundling FFmpeg 7.x DLLs from $ffmpegBin ..." -ForegroundColor Cyan
    Copy-Item -Path (Join-Path $ffmpegBin "*.dll") -Destination $InstallDir -Force
} else {
    Write-Warning "[kagami-win] avcodec-61.dll not found in WinGet cache; install with: winget install Gyan.FFmpeg.Shared --version 7.1.1"
}

# Create Desktop shortcut with C1 Dual Optical Glass icon
$desktop = [Environment]::GetFolderPath("Desktop")
$shortcutPath = Join-Path $desktop "Kagami.lnk"
$exePath = Join-Path $InstallDir "KagamiWin.exe"
$wsh = New-Object -ComObject WScript.Shell
$sc = $wsh.CreateShortcut($shortcutPath)
$sc.TargetPath = $exePath
$sc.WorkingDirectory = $InstallDir
$sc.IconLocation = "$exePath,0"
$sc.Description = "Kagami Native Cloud App Projection Client"
$sc.Save()

Write-Host "[kagami-win] Installed -> $exePath" -ForegroundColor Green
Write-Host "[kagami-win] Desktop shortcut -> $shortcutPath" -ForegroundColor Green
