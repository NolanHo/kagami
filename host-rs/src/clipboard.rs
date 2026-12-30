// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Bidirectional Wayland / KDE Klipper clipboard bridge for desktop streaming.

use std::io::Write;
use std::process::{Command, Stdio};
use tracing::debug;
use zbus::{Connection, Proxy};

const KLIPPER_DEST: &str = "org.kde.klipper";
const KLIPPER_PATH: &str = "/klipper";
const KLIPPER_IFACE: &str = "org.kde.klipper.klipper";

/// Maximum clipboard text payload synced across the control stream (256 KiB).
pub const MAX_CLIPBOARD_BYTES: usize = 256 * 1024;

/// Reads current host clipboard text via KDE Klipper D-Bus (zero subprocesses),
/// falling back to `wl-paste` if Klipper is unavailable.
pub async fn read_host_clipboard() -> Option<String> {
    if let Ok(conn) = Connection::session().await {
        if let Ok(proxy) = Proxy::new(&conn, KLIPPER_DEST, KLIPPER_PATH, KLIPPER_IFACE).await {
            if let Ok(text) = proxy
                .call::<_, _, String>("getClipboardContents", &())
                .await
            {
                if !text.is_empty() && text.len() <= MAX_CLIPBOARD_BYTES {
                    return Some(text);
                }
                return None;
            }
        }
    }

    // Fallback for non-KDE Wayland environments when wl-clipboard is installed.
    let out = Command::new("wl-paste")
        .args(["--no-newline", "--type", "text/plain;charset=utf-8"])
        .output()
        .ok()?;
    if !out.status.success() || out.stdout.is_empty() || out.stdout.len() > MAX_CLIPBOARD_BYTES {
        return None;
    }
    String::from_utf8(out.stdout).ok()
}

/// Writes UTF-8 clipboard text into the host desktop via KDE Klipper D-Bus,
/// falling back to `wl-copy` if Klipper is unavailable.
pub async fn write_host_clipboard(text: &str) -> bool {
    if text.is_empty() || text.len() > MAX_CLIPBOARD_BYTES {
        return false;
    }

    if let Ok(conn) = Connection::session().await {
        if let Ok(proxy) = Proxy::new(&conn, KLIPPER_DEST, KLIPPER_PATH, KLIPPER_IFACE).await {
            if proxy
                .call::<_, _, ()>("setClipboardContents", &(text,))
                .await
                .is_ok()
            {
                debug!(bytes = text.len(), "Synced client clipboard to KDE Klipper");
                return true;
            }
        }
    }

    if let Ok(mut child) = Command::new("wl-copy")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    {
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(text.as_bytes());
        }
        if let Ok(st) = child.wait() {
            if st.success() {
                debug!(bytes = text.len(), "Synced client clipboard via wl-copy");
                return true;
            }
        }
    }

    false
}
