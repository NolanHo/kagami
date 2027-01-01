# Copyright 2026 NolanHo
# SPDX-License-Identifier: Apache-2.0
# Installs kagami-host.exe (Rust + C++ DXGI/AMF/NVENC/QSV/WASAPI) on Windows 11,
# bundles FFmpeg 7.x DLLs, opens UDP 48910 firewall, and starts the daemon.

param(
    [string]$BinaryPath = "",
    [int]$Port = 48910,
    [string]$Codec = "hevc",
    [switch]$StartService,
    [switch]$ReattachConsole
)

if ($ReattachConsole) {
    # Reattach an active or disconnected RDP user session back to the local GPU console
    # so DXGI Desktop Duplication runs at native 60-120 Hz instead of RDP's 32 Hz virtual adapter.
    $line = (qwinsta | Select-String $env:USERNAME | Select-Object -First 1).ToString()
    if ($line -match "\b(\d+)\b") {
        $sid = $Matches[1]
        Write-Host "[kagami-host-win] Reattaching session $sid ($env:USERNAME) to hardware console..." -ForegroundColor Cyan
        & tscon $sid /dest:console
    }
}

$ErrorActionPreference = "Stop"
$InstallDir = Join-Path $env:LOCALAPPDATA "KagamiHost"
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null

if (-not $BinaryPath) {
    $candidates = @(
        (Join-Path $PSScriptRoot "..\target\release\kagami-host.exe"),
        (Join-Path $PSScriptRoot "..\target\x86_64-pc-windows-gnu\release\kagami-host.exe"),
        (Join-Path $InstallDir "kagami-host.exe")
    )
    $BinaryPath = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $BinaryPath -or -not (Test-Path $BinaryPath)) {
    throw "kagami-host.exe not found. Build with 'cargo build --release' or pass -BinaryPath."
}

$destExe = Join-Path $InstallDir "kagami-host.exe"
if ((Resolve-Path $BinaryPath).Path -ne $destExe) {
    Copy-Item -Path $BinaryPath -Destination $destExe -Force
}

# Copy FFmpeg 7.x shared DLLs from %LOCALAPPDATA%\Kagami or WinGet cache if missing
if (-not (Test-Path (Join-Path $InstallDir "avcodec-61.dll"))) {
    $ffDir = Join-Path $env:LOCALAPPDATA "Kagami"
    if (-not (Test-Path (Join-Path $ffDir "avcodec-61.dll"))) {
        $wingetPkgs = Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Packages"
        $ffDir = Get-ChildItem -Path $wingetPkgs -Filter "avcodec-61.dll" -Recurse -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty DirectoryName
    }
    if ($ffDir -and (Test-Path (Join-Path $ffDir "avcodec-61.dll"))) {
        Write-Host "[kagami-host-win] Bundling FFmpeg 7.x DLLs from $ffDir ..." -ForegroundColor Cyan
        Copy-Item -Path (Join-Path $ffDir "*.dll") -Destination $InstallDir -Force
    }
}

# Add UDP firewall rule if running elevated (best-effort)
try {
    $ruleName = "Kagami Cloud App Host (UDP $Port)"
    if (-not (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol UDP -LocalPort $Port -Action Allow | Out-Null
        Write-Host "[kagami-host-win] Opened Windows Firewall UDP/$Port" -ForegroundColor Green
    }
} catch {
    Write-Host "[kagami-host-win] Note: run elevated once if remote LAN clients are blocked by Windows Firewall on UDP/$Port." -ForegroundColor Yellow
}

# Grant standard users write access to usbmmIdd custom monitor modes key (for dynamic arbitrary ResizeSession)
try {
    $iddKeyPath = "SOFTWARE\Microsoft\Windows NT\CurrentVersion\WUDF\Services\usbmmIdd\Parameters\Monitors"
    $iddReg = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($iddKeyPath, [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree, [System.Security.AccessControl.RegistryRights]::ChangePermissions)
    if ($iddReg) {
        $acl = $iddReg.GetAccessControl()
        $rule = New-Object System.Security.AccessControl.RegistryAccessRule("BUILTIN\Users", "SetValue,QueryValues", "Allow")
        $acl.AddAccessRule($rule)
        $iddReg.SetAccessControl($acl)
        $iddReg.Close()
        Write-Host "[kagami-host-win] Enabled dynamic arbitrary resolution permissions for usbmmIdd" -ForegroundColor Green
    }
} catch {
    # Best-effort; elevated Scheduled Task already has full access.
}

Write-Host "[kagami-host-win] Installed -> $destExe" -ForegroundColor Green

if ($StartService) {
    $taskName = "KagamiHost"
    Get-Process kagami-host -ErrorAction SilentlyContinue | Stop-Process -Force
    $action = New-ScheduledTaskAction -Execute $destExe -Argument "--bind 0.0.0.0:$Port --codec $Codec" -WorkingDirectory $InstallDir
    $trigger = New-ScheduledTaskTrigger -AtLogOn
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    try {
        $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Highest
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
    } catch {
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -Force | Out-Null
    }
    Start-ScheduledTask -TaskName $taskName
    Start-Sleep -Seconds 1
    $running = Get-Process kagami-host -ErrorAction SilentlyContinue
    if ($running) {
        Write-Host "[kagami-host-win] Running persistently in background (PID=$($running.Id), UDP/$Port, idle 0% GPU)" -ForegroundColor Green
    }
} else {
    Write-Host "[kagami-host-win] Run: & `"$destExe`" --bind 0.0.0.0:$Port --codec $Codec (or pass -StartService)" -ForegroundColor Cyan
}
