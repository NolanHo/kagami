// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! XDG Desktop Portal ScreenCast + RemoteDesktop backend for live KDE Plasma streaming.

use anyhow::{anyhow, Context, Result};
use futures_util::StreamExt;
use std::collections::HashMap;
use std::fs;
use std::os::fd::{AsRawFd, OwnedFd};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use tracing::{debug, info};
use zbus::zvariant::{ObjectPath, OwnedObjectPath, OwnedValue, Value};
use zbus::{Connection, MatchRule, MessageStream, Proxy};

use crate::protocol::InputEvent;

const PORTAL_DEST: &str = "org.freedesktop.portal.Desktop";
const PORTAL_PATH: &str = "/org/freedesktop/portal/desktop";
const IFACE_REMOTE_DESKTOP: &str = "org.freedesktop.portal.RemoteDesktop";
const IFACE_SCREEN_CAST: &str = "org.freedesktop.portal.ScreenCast";
const IFACE_REQUEST: &str = "org.freedesktop.portal.Request";
const SCREENSAVER_DEST: &str = "org.freedesktop.ScreenSaver";
const SCREENSAVER_PATH: &str = "/ScreenSaver";
const SCREENSAVER_IFACE: &str = "org.freedesktop.ScreenSaver";

static TOKEN_SEQ: AtomicU64 = AtomicU64::new(1);

pub struct PortalSession {
    proxy: Proxy<'static>,
    session_handle: OwnedObjectPath,
    pub pipewire_fd: OwnedFd,
    pub stream_node_id: u32,
    pub width: u32,
    pub height: u32,
}

impl PortalSession {
    /// Captures the live physical desktop monitor via XDG ScreenCast + RemoteDesktop Portal.
    /// Persists the `restore_token` to `token_path` so KDE/GNOME only asks permission once.
    pub async fn start_live_desktop(token_path: &Path) -> Result<Self> {
        let saved_token = fs::read_to_string(token_path)
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());

        let conn = Connection::session()
            .await
            .context("connect to user session D-Bus (is KDE/GNOME session active?)")?;

        // Check KDE/desktop lock screen state upfront: Wayland ScreenCast Portal intentionally
        // emits pure black frames while kscreenlocker is active, causing silent black screens.
        if let Ok(ss_proxy) =
            Proxy::new(&conn, SCREENSAVER_DEST, SCREENSAVER_PATH, SCREENSAVER_IFACE).await
        {
            if ss_proxy
                .call::<_, _, bool>("GetActive", &())
                .await
                .unwrap_or(false)
            {
                return Err(anyhow!(
                    "主机当前处于 KDE 锁屏状态，Wayland 安全策略会屏蔽物理屏幕画面（导致黑屏）。请先在 Arch 上解锁，或改用「独立无头桌面」。"
                ));
            }
            // If unlocked but idle-dimmed, gently wake display activity so KWin emits frames.
            let _ = ss_proxy.call::<_, _, ()>("SimulateUserActivity", &()).await;
        }

        let unique_name = conn
            .unique_name()
            .ok_or_else(|| anyhow!("D-Bus connection has no unique name"))?
            .as_str()
            .trim_start_matches(':')
            .replace('.', "_");

        let rd_proxy = Proxy::new(&conn, PORTAL_DEST, PORTAL_PATH, IFACE_REMOTE_DESKTOP).await?;
        let sc_proxy = Proxy::new(&conn, PORTAL_DEST, PORTAL_PATH, IFACE_SCREEN_CAST).await?;

        // 1. CreateSession
        let req_tok = next_token("create");
        let sess_tok = next_token("sess");
        let mut opts: HashMap<&str, Value<'_>> = HashMap::new();
        opts.insert("handle_token", Value::from(req_tok.as_str()));
        opts.insert("session_handle_token", Value::from(sess_tok.as_str()));

        let resp = call_portal_request(&conn, &unique_name, &req_tok, async {
            let _: OwnedObjectPath = rd_proxy.call("CreateSession", &(opts,)).await?;
            Ok(())
        })
        .await
        .context("RemoteDesktop.CreateSession failed")?;

        let session_handle_str: String = resp
            .get("session_handle")
            .and_then(|v| String::try_from(v.clone()).ok())
            .ok_or_else(|| anyhow!("CreateSession response missing session_handle"))?;
        let session_handle = OwnedObjectPath::try_from(session_handle_str)?;

        // 2. SelectDevices (Keyboard=1 | Pointer=2 => 3, persist_mode=2 PersistUntilRevoked)
        let req_tok = next_token("devices");
        let mut dev_opts: HashMap<&str, Value<'_>> = HashMap::new();
        dev_opts.insert("handle_token", Value::from(req_tok.as_str()));
        dev_opts.insert("types", Value::from(3u32));
        dev_opts.insert("persist_mode", Value::from(2u32));
        if let Some(tok) = saved_token.as_deref() {
            dev_opts.insert("restore_token", Value::from(tok));
        }

        let _ = call_portal_request(&conn, &unique_name, &req_tok, async {
            let _: OwnedObjectPath = rd_proxy
                .call("SelectDevices", &(&session_handle, dev_opts))
                .await?;
            Ok(())
        })
        .await
        .context("RemoteDesktop.SelectDevices failed")?;

        // 3. ScreenCast.SelectSources (Monitor=1, cursor_mode=1 Hidden).
        // Stripping the cursor from the video stream allows the Apple client to render its
        // native 120Hz ProMotion hardware cursor at 0ms latency with zero double-cursor ghosting!
        // Per xdg-desktop-portal spec, `persist_mode` and `restore_token` belong exclusively
        // on `RemoteDesktop.SelectDevices` for combined sessions; passing them here causes
        // `org.freedesktop.portal.Error.InvalidArgument: Remote desktop sessions cannot persist`.
        let req_tok = next_token("sources");
        let mut src_opts: HashMap<&str, Value<'_>> = HashMap::new();
        src_opts.insert("handle_token", Value::from(req_tok.as_str()));
        src_opts.insert("types", Value::from(1u32));
        src_opts.insert("multiple", Value::from(false));
        src_opts.insert("cursor_mode", Value::from(1u32));

        let _ = call_portal_request(&conn, &unique_name, &req_tok, async {
            let _: OwnedObjectPath = sc_proxy
                .call("SelectSources", &(&session_handle, src_opts))
                .await?;
            Ok(())
        })
        .await
        .context("ScreenCast.SelectSources failed")?;

        // 4. Start (uses restore_token silently if previously approved; otherwise asks once on host)
        info!(
            has_token = saved_token.is_some(),
            "Starting XDG Portal Live Desktop session"
        );
        let req_tok = next_token("start");
        let mut start_opts: HashMap<&str, Value<'_>> = HashMap::new();
        start_opts.insert("handle_token", Value::from(req_tok.as_str()));

        let start_resp = call_portal_request(&conn, &unique_name, &req_tok, async {
            let _: OwnedObjectPath = rd_proxy
                .call("Start", &(&session_handle, "", start_opts))
                .await?;
            Ok(())
        })
        .await
        .context(
            "Live Desktop portal Start cancelled or timed out (approve once on host screen)",
        )?;

        // Persist restore_token so future connects skip the prompt
        if let Some(tok_val) = start_resp.get("restore_token") {
            if let Ok(tok_str) = String::try_from(tok_val.clone()) {
                if !tok_str.is_empty() {
                    if let Some(parent) = token_path.parent() {
                        let _ = fs::create_dir_all(parent);
                    }
                    let _ = fs::write(token_path, &tok_str);
                    #[cfg(unix)]
                    {
                        use std::os::unix::fs::PermissionsExt;
                        let _ = fs::set_permissions(token_path, fs::Permissions::from_mode(0o600));
                    }
                    info!("Saved XDG Portal restore_token for future silent reconnects");
                }
            }
        }

        let streams_val = start_resp
            .get("streams")
            .ok_or_else(|| anyhow!("Portal Start response contained no PipeWire streams"))?;
        let streams: Vec<(u32, HashMap<String, OwnedValue>)> =
            Vec::try_from(streams_val.clone()).context("decode portal streams array")?;
        let (stream_node_id, stream_props) = streams
            .into_iter()
            .next()
            .ok_or_else(|| anyhow!("Portal returned empty stream list"))?;

        let (mut width, mut height) = (1920u32, 1080u32);
        if let Some(size_val) = stream_props.get("size") {
            if let Ok((w, h)) = <(i32, i32)>::try_from(size_val.clone()) {
                if w > 0 && h > 0 {
                    width = w as u32;
                    height = h as u32;
                }
            }
        }
        info!(
            node_id = stream_node_id,
            width, height, "Live Desktop portal stream granted"
        );

        let empty_opts: HashMap<&str, Value<'_>> = HashMap::new();
        let zfd: zbus::zvariant::OwnedFd = sc_proxy
            .call("OpenPipeWireRemote", &(&session_handle, empty_opts))
            .await
            .context("ScreenCast.OpenPipeWireRemote failed")?;
        let pipewire_fd: OwnedFd = zfd.into();
        debug!(fd = pipewire_fd.as_raw_fd(), "Opened PipeWire remote FD");

        Ok(Self {
            proxy: rd_proxy,
            session_handle,
            pipewire_fd,
            stream_node_id,
            width,
            height,
        })
    }

    pub fn input_handle(&self) -> PortalInput {
        PortalInput {
            proxy: self.proxy.clone(),
            session_handle: self.session_handle.clone(),
            stream_node_id: self.stream_node_id,
            logical_width: self.width,
            logical_height: self.height,
        }
    }
}

#[derive(Clone)]
pub struct PortalInput {
    /// Cached D-Bus proxy to `org.freedesktop.portal.RemoteDesktop` for sub-ms input injection.
    proxy: Proxy<'static>,
    session_handle: OwnedObjectPath,
    stream_node_id: u32,
    /// Logical Wayland stream coordinate space reported by `stream_props["size"]`.
    /// Under HiDPI / fractional scaling (e.g. 2560x1600 @ 1.75x -> 1463x914), KWin expects
    /// `NotifyPointerMotionAbsolute` in this logical space, NOT physical PipeWire buffer pixels.
    logical_width: u32,
    logical_height: u32,
}

impl PortalInput {
    pub async fn inject(&self, ev: InputEvent) {
        let proxy = &self.proxy;
        let empty: HashMap<&str, Value<'_>> = HashMap::new();
        let width = self.logical_width.max(1) as f64;
        let height = self.logical_height.max(1) as f64;

        let res: zbus::Result<()> = match ev {
            InputEvent::MouseMove { x_norm, y_norm } => {
                let x = (x_norm.clamp(0.0, 1.0) as f64) * width;
                let y = (y_norm.clamp(0.0, 1.0) as f64) * height;
                proxy
                    .call(
                        "NotifyPointerMotionAbsolute",
                        &(&self.session_handle, &empty, self.stream_node_id, x, y),
                    )
                    .await
            }
            InputEvent::MouseMoveRelative { dx, dy } => {
                proxy
                    .call(
                        "NotifyPointerMotion",
                        &(&self.session_handle, &empty, dx as f64, dy as f64),
                    )
                    .await
            }
            InputEvent::MouseButton {
                button,
                pressed,
                x_norm,
                y_norm,
            } => {
                if x_norm >= 0.0 && y_norm >= 0.0 {
                    let x = (x_norm.clamp(0.0, 1.0) as f64) * width;
                    let y = (y_norm.clamp(0.0, 1.0) as f64) * height;
                    let _ = proxy
                        .call::<_, _, ()>(
                            "NotifyPointerMotionAbsolute",
                            &(&self.session_handle, &empty, self.stream_node_id, x, y),
                        )
                        .await;
                }
                let btn_code: i32 = match button {
                    1 => 0x110,
                    2 => 0x111,
                    3 => 0x112,
                    4 => 0x113,
                    5 => 0x114,
                    _ => 0x110,
                };
                let state: u32 = if pressed { 1 } else { 0 };
                proxy
                    .call(
                        "NotifyPointerButton",
                        &(&self.session_handle, &empty, btn_code, state),
                    )
                    .await
            }
            InputEvent::MouseScroll { dx, dy } => {
                // Smooth pixel scrolling (already normalized by client for trackpad vs wheel).
                let mut opts: HashMap<&str, Value<'_>> = HashMap::new();
                opts.insert("finish", Value::from(false));
                proxy
                    .call(
                        "NotifyPointerAxis",
                        &(&self.session_handle, &opts, dx as f64, dy as f64),
                    )
                    .await
            }
            InputEvent::KeyEvent {
                evdev_code,
                pressed,
            } => {
                let state: u32 = if pressed { 1 } else { 0 };
                proxy
                    .call(
                        "NotifyKeyboardKeycode",
                        &(&self.session_handle, &empty, evdev_code as i32, state),
                    )
                    .await
            }
        };

        if let Err(e) = res {
            debug!(error = %e, "portal input injection warning");
        }
    }
}

fn next_token(prefix: &str) -> String {
    let n = TOKEN_SEQ.fetch_add(1, Ordering::Relaxed);
    format!("kagami_{prefix}_{n}_{}", std::process::id())
}

async fn call_portal_request<F>(
    conn: &Connection,
    unique_name: &str,
    handle_token: &str,
    invoke: F,
) -> Result<HashMap<String, OwnedValue>>
where
    F: std::future::Future<Output = Result<()>>,
{
    let req_path = format!("/org/freedesktop/portal/desktop/request/{unique_name}/{handle_token}");
    let rule = MatchRule::builder()
        .msg_type(zbus::message::Type::Signal)
        .interface(IFACE_REQUEST)?
        .member("Response")?
        .path(ObjectPath::try_from(req_path.as_str())?)?
        .build();

    let mut stream = MessageStream::for_match_rule(rule, conn, Some(4)).await?;
    invoke.await?;

    if let Some(msg) = stream.next().await {
        let msg = msg?;
        let (code, results): (u32, HashMap<String, OwnedValue>) = msg.body().deserialize()?;
        if code != 0 {
            return Err(anyhow!(
                "portal request rejected or cancelled (response code = {code})"
            ));
        }
        return Ok(results);
    }
    Err(anyhow!("portal Response signal stream ended unexpectedly"))
}
