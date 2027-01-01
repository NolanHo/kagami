// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Headless Wayland compositor backend (`labwc` + `zwlr_screencopy` damage + virtual input).
//!
//! Integrates compositor `Event::Damage` rectangles directly with the v0.3
//! [`TileHybridTracker`] (64×64 dirty-tile hybrid coding) and supports live
//! dynamic output resizing via `wlr-randr`.

use anyhow::{anyhow, Context, Result};
use bytes::Bytes;
use memmap2::MmapMut;
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::Write;
use std::os::fd::{AsFd, AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering};
use std::sync::mpsc as std_mpsc;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::mpsc as tokio_mpsc;
use tracing::{debug, info, warn};
use wayland_client::protocol::{
    wl_buffer, wl_keyboard, wl_output, wl_pointer, wl_registry, wl_seat, wl_shm, wl_shm_pool,
};
use wayland_client::{Connection, Dispatch, QueueHandle, WEnum};
use wayland_protocols_misc::zwp_virtual_keyboard_v1::client::{
    zwp_virtual_keyboard_manager_v1, zwp_virtual_keyboard_v1,
};
use wayland_protocols_wlr::screencopy::v1::client::{
    zwlr_screencopy_frame_v1, zwlr_screencopy_manager_v1,
};
use wayland_protocols_wlr::virtual_pointer::v1::client::{
    zwlr_virtual_pointer_manager_v1, zwlr_virtual_pointer_v1,
};

use crate::algo::tile_hybrid::{encode_tile_patch_png, TileHybridTracker, TileRect};
use crate::protocol::{
    InputEvent, VideoFramePacket, FLAG_FULL_FRAME, FLAG_KEYFRAME, FLAG_STILL_REFINEMENT,
    FRAME_KIND_LOSSLESS_PNG,
};

pub struct HeadlessLaunchSpec {
    pub session_tag: String,
    pub command: String,
    pub args: Vec<String>,
    pub working_dir: Option<PathBuf>,
    pub env: HashMap<String, String>,
    pub width: u32,
    pub height: u32,
    pub scale: f32,
    pub fps: u32,
    pub pulse_sink: Option<String>,
    pub still_delay_ms: u64,
    pub lossless_enabled: Arc<AtomicBool>,
    pub cursor_overlay: Arc<AtomicBool>,
    pub vsync_phase_adjust_us: Arc<AtomicI64>,
    pub is_desktop: bool,
}

#[derive(Clone)]
pub struct HeadlessInputHandle {
    tx: std_mpsc::Sender<InputEvent>,
}

impl HeadlessInputHandle {
    pub fn send(&self, ev: InputEvent) {
        let _ = self.tx.send(ev);
    }
}

pub struct HeadlessRunner {
    child: Mutex<Child>,
    temp_dir: PathBuf,
    xdg_runtime: String,
    wayland_display: String,
    target_fps: u32,
    running: Arc<AtomicBool>,
    force_refresh: Arc<AtomicBool>,
    refresh_wakeup_fd: Arc<OwnedFd>,
    pub input: HeadlessInputHandle,
}

impl HeadlessRunner {
    /// Returns `true` once the headless `labwc` compositor process has exited
    /// (for non-desktop apps spawned with `labwc -S`, this fires as soon as the app quits).
    pub fn has_exited(&self) -> bool {
        matches!(
            self.child.lock().ok().and_then(|mut c| c.try_wait().ok()),
            Some(Some(_))
        )
    }

    /// Forces the headless capture thread to immediately re-emit the latest frame
    /// (ensures instant IDR keyframe on client attach / resume even on a static screen).
    pub fn trigger_refresh(&self) {
        self.force_refresh.store(true, Ordering::Release);
        let val: u64 = 1;
        unsafe {
            libc::write(
                self.refresh_wakeup_fd.as_raw_fd(),
                &val as *const u64 as *const libc::c_void,
                std::mem::size_of::<u64>(),
            );
        }
    }

    /// Dynamically resizes the headless Wayland output (`HEADLESS-1`) with optional HiDPI
    /// scale factor (`--scale`) so Retina Mac clients get pixel-exact 1:1 sharpness without
    /// restarting the running app or session.
    pub fn resize(&self, width: u32, height: u32, scale: f32) -> Result<()> {
        let w = width.clamp(320, 3840) & !1;
        let h = height.clamp(240, 2160) & !1;
        let sc = scale.clamp(1.0, 2.5);
        let mode = format!("{w}x{h}@{}Hz", self.target_fps);
        let scale_str = format!("{sc:.2}");
        let status = Command::new("wlr-randr")
            .args([
                "--output",
                "HEADLESS-1",
                "--custom-mode",
                &mode,
                "--scale",
                &scale_str,
            ])
            .env("XDG_RUNTIME_DIR", &self.xdg_runtime)
            .env("WAYLAND_DISPLAY", &self.wayland_display)
            .status()
            .context("spawn wlr-randr for dynamic resize")?;
        if !status.success() {
            return Err(anyhow!(
                "wlr-randr dynamic resize to {mode} scale={scale_str} failed"
            ));
        }
        info!(
            width = w,
            height = h,
            scale = sc,
            "Dynamically resized headless Wayland output (Retina aligned)"
        );
        self.trigger_refresh();
        Ok(())
    }

    /// Spawns a completely headless GPU-accelerated `labwc` Wayland compositor + XWayland,
    /// launches the target app inside it (zero monitor wakeup, zero KDE/GNOME dependency),
    /// captures frames via `zwlr_screencopy_manager_v1` (`copy_with_damage`), injects absolute &
    /// relative pointer + keyboard input on a dedicated Wayland thread, and emits Progressive Lossless PNG refinement frames.
    pub fn start(
        spec: HeadlessLaunchSpec,
        raw_frame_tx: std_mpsc::SyncSender<(Bytes, u32, u32, &'static str)>,
        refinement_tx: tokio_mpsc::Sender<VideoFramePacket>,
        frame_counter: Arc<AtomicU64>,
    ) -> Result<Self> {
        let xdg_runtime = std::env::var("XDG_RUNTIME_DIR")
            .unwrap_or_else(|_| format!("/run/user/{}", unsafe { libc::getuid() }));

        let temp_dir = PathBuf::from(format!("/tmp/kagami-headless-{}", spec.session_tag));
        let _ = fs::remove_dir_all(&temp_dir);
        fs::create_dir_all(&temp_dir)?;

        let rc_xml = if spec.is_desktop {
            r#"<?xml version="1.0"?>
<labwc_config>
  <core>
    <decoration>server</decoration>
  </core>
  <theme>
    <name>kagami-dark</name>
    <cornerRadius>8</cornerRadius>
  </theme>
  <focus>
    <followMouse>no</followMouse>
    <raiseOnFocus>yes</raiseOnFocus>
  </focus>
  <placement>
    <policy>automatic</policy>
  </placement>
  <keyboard>
    <default />
    <keybind key="A-Space">
      <action name="Execute" command="fuzzel" />
    </keybind>
  </keyboard>
  <mouse>
    <default />
  </mouse>
</labwc_config>
"#
        } else {
            r#"<?xml version="1.0"?>
<labwc_config>
  <core>
    <decoration>client</decoration>
  </core>
  <focus>
    <followMouse>yes</followMouse>
    <raiseOnFocus>yes</raiseOnFocus>
  </focus>
  <placement>
    <policy>center</policy>
  </placement>
  <mouse>
    <default />
    <context name="Desktop">
      <mousebind button="Left" action="Press"><action name="None" /></mousebind>
      <mousebind button="Right" action="Press"><action name="None" /></mousebind>
      <mousebind button="Middle" action="Press"><action name="None" /></mousebind>
    </context>
  </mouse>
  <windowRules>
    <windowRule identifier="*" serverDecoration="no">
      <action name="MoveTo" x="0" y="0" />
      <action name="Focus" />
    </windowRule>
    <windowRule title="*" serverDecoration="no">
      <action name="MoveTo" x="0" y="0" />
      <action name="Focus" />
    </windowRule>
  </windowRules>
</labwc_config>
"#
        };
        fs::write(temp_dir.join("rc.xml"), rc_xml)?;

        if spec.is_desktop {
            let menu_xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<openbox_menu>
  <menu id="root-menu" label="Kagami Desktop">
    <item label="应用启动器 (Alt+Space)"><action name="Execute" command="fuzzel" /></item>
    <separator />
    <item label="Dolphin 文件管理器"><action name="Execute" command="dolphin" /></item>
    <item label="Kitty 终端"><action name="Execute" command="kitty" /></item>
    <item label="Ardia 浏览器"><action name="Execute" command="ardia" /></item>
    <separator />
    <item label="Amatsutsumi (天津罪)"><action name="Execute" command="bash -lc '$HOME/galgame/Amatsutsumi/launch.sh'" /></item>
    <item label="Steam"><action name="Execute" command="steam" /></item>
    <item label="Waydroid 安卓"><action name="Execute" command="waydroid show-full-ui" /></item>
  </menu>
</openbox_menu>
"#;
            fs::write(temp_dir.join("menu.xml"), menu_xml)?;
        }

        let env_file = temp_dir.join("wayland.env");
        let startup_sh = temp_dir.join("startup.sh");
        let mut script = String::from("#!/usr/bin/env bash\n");
        script.push_str(&format!(
            "printf 'WAYLAND_DISPLAY=%s\\nDISPLAY=%s\\n' \"${{WAYLAND_DISPLAY:-}}\" \"${{DISPLAY:-}}\" > {}\n",
            shell_quote(&env_file.to_string_lossy())
        ));
        let init_scale = spec.scale.clamp(1.0, 2.5);
        script.push_str(&format!(
            "wlr-randr --output HEADLESS-1 --custom-mode {}x{}@{}Hz --scale {:.2} >/dev/null 2>&1 || true\n",
            spec.width, spec.height, spec.fps, init_scale
        ));
        if spec.is_desktop && init_scale >= 1.5 {
            script.push_str(&format!(
                "export QT_ENABLE_HIGHDPI_SCALING=1\nexport GDK_SCALE={}\n",
                init_scale.round() as u32
            ));
        }
        if let Some(sink) = &spec.pulse_sink {
            script.push_str(&format!("export PULSE_SINK={}\n", shell_quote(sink)));
        }
        for (k, v) in &spec.env {
            script.push_str(&format!("export {}={}\n", k, shell_quote(v)));
        }
        if spec.is_desktop {
            // Draw anime wallpaper on headless desktop (if available) + open Dolphin ready for use
            script.push_str(
                r##"if command -v swaybg >/dev/null 2>&1; then
  WP=""
  for cand in "$HOME/Pictures/Wallpapers/hyprland_kath.png" "$HOME/Pictures/Wallpapers/purple_leaves.png" "$HOME/Pictures/Wallpapers/pixel_sakura_static.png"; do
    if [ -f "$cand" ]; then WP="$cand"; break; fi
  done
  if [ -n "$WP" ]; then
    swaybg -i "$WP" -m fill >/dev/null 2>&1 &
  else
    swaybg -c "#141022" >/dev/null 2>&1 &
  fi
fi
"##,
            );
        }
        if let Some(wd) = &spec.working_dir {
            script.push_str(&format!(
                "cd {} || true\n",
                shell_quote(&wd.to_string_lossy())
            ));
        }
        let mut cmd_line = shell_quote(&spec.command);
        for a in &spec.args {
            cmd_line.push(' ');
            cmd_line.push_str(&shell_quote(a));
        }
        script.push_str(&format!("exec {cmd_line}\n"));
        fs::write(&startup_sh, script)?;

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&startup_sh, fs::Permissions::from_mode(0o755))?;
        }

        let log_file = File::create(temp_dir.join("labwc.log"))?;
        let log_err = log_file.try_clone()?;

        let mut labwc_cmd = Command::new("labwc");
        // For projected apps/games, use `-S` (--session) so labwc exits automatically the instant
        // the user quits the app from inside its UI, letting the client close the window natively!
        // For persistent headless desktops, keep `-s` (--startup) so closing Dolphin keeps desktop alive.
        let session_flag = if spec.is_desktop { "-s" } else { "-S" };
        labwc_cmd
            .args([
                "-C",
                &temp_dir.to_string_lossy(),
                session_flag,
                &startup_sh.to_string_lossy(),
            ])
            .env("XDG_RUNTIME_DIR", &xdg_runtime)
            .env("WLR_BACKENDS", "headless")
            .env("WLR_LIBINPUT_NO_DEVICES", "1")
            .env("WLR_RENDERER", "gles2")
            .env("WLR_HEADLESS_OUTPUTS", "1")
            .env_remove("WAYLAND_DISPLAY")
            .env_remove("DISPLAY")
            .stdin(Stdio::null())
            .stdout(Stdio::from(log_file))
            .stderr(Stdio::from(log_err))
            .process_group(0);
        // Propagate isolated virtual audio sink to labwc itself so any app launched via
        // desktop menus or app launchers (fuzzel/ardia/kitty/steam) routes audio into Kagami!
        if let Some(sink) = &spec.pulse_sink {
            labwc_cmd.env("PULSE_SINK", sink);
        }
        let child = labwc_cmd
            .spawn()
            .context("spawn headless labwc compositor (is `labwc` installed?)")?;

        // Wait up to 5s for startup.sh to report the new WAYLAND_DISPLAY
        let mut wayland_display = String::new();
        for _ in 0..100 {
            if let Ok(txt) = fs::read_to_string(&env_file) {
                for line in txt.lines() {
                    if let Some(val) = line.strip_prefix("WAYLAND_DISPLAY=") {
                        if !val.trim().is_empty() {
                            wayland_display = val.trim().to_string();
                        }
                    }
                }
                if !wayland_display.is_empty() {
                    break;
                }
            }
            std::thread::sleep(Duration::from_millis(50));
        }

        if wayland_display.is_empty() {
            let log_txt = fs::read_to_string(temp_dir.join("labwc.log")).unwrap_or_default();
            return Err(anyhow!(
                "headless labwc failed to publish WAYLAND_DISPLAY; log:\n{log_txt}"
            ));
        }

        // Brief grace wait so wlr-randr finishes setting the exact requested mode
        std::thread::sleep(Duration::from_millis(200));

        let sock_path = Path::new(&xdg_runtime).join(&wayland_display);
        info!(
            socket = %sock_path.display(),
            pid = child.id(),
            res = format_args!("{}x{}@{}", spec.width, spec.height, spec.fps),
            "Headless Wayland session ready"
        );

        let efd = unsafe { libc::eventfd(0, libc::EFD_NONBLOCK | libc::EFD_CLOEXEC) };
        if efd < 0 {
            return Err(anyhow!("eventfd creation failed"));
        }
        let wakeup_fd = Arc::new(unsafe { OwnedFd::from_raw_fd(efd) });
        let (input_tx, input_rx) = std_mpsc::channel::<InputEvent>();
        let running = Arc::new(AtomicBool::new(true));
        let force_refresh = Arc::new(AtomicBool::new(false));

        let run_flag = running.clone();
        let refresh_flag = force_refresh.clone();
        let wake_clone = wakeup_fd.clone();
        let target_fps = spec.fps.max(1);
        let still_delay = Duration::from_millis(spec.still_delay_ms);
        let lossless_enabled = spec.lossless_enabled;
        let cursor_overlay = spec.cursor_overlay;
        let vsync_phase_adjust_us = spec.vsync_phase_adjust_us;
        let sock_for_input = sock_path.clone();
        let run_for_input = running.clone();

        // Dedicated zero-contention Wayland input thread (never blocked by screencopy or PNG encode!)
        std::thread::Builder::new()
            .name(format!("kagami-wl-in-{}", spec.session_tag))
            .spawn(move || {
                if let Err(e) = run_wayland_input_loop(sock_for_input, run_for_input, input_rx) {
                    warn!(error = %e, "Headless Wayland dedicated input loop exited");
                }
            })?;

        std::thread::Builder::new()
            .name(format!("kagami-wl-cap-{}", spec.session_tag))
            .spawn(move || {
                if let Err(e) = run_wayland_capture_loop(
                    sock_path,
                    run_flag,
                    refresh_flag,
                    wake_clone,
                    raw_frame_tx,
                    refinement_tx,
                    frame_counter,
                    target_fps,
                    still_delay,
                    lossless_enabled,
                    cursor_overlay,
                    vsync_phase_adjust_us,
                ) {
                    warn!(error = %e, "Headless Wayland capture loop exited");
                }
            })?;

        Ok(Self {
            child: Mutex::new(child),
            temp_dir,
            xdg_runtime,
            wayland_display,
            target_fps,
            running,
            force_refresh,
            refresh_wakeup_fd: wakeup_fd,
            input: HeadlessInputHandle { tx: input_tx },
        })
    }
}

impl Drop for HeadlessRunner {
    fn drop(&mut self) {
        self.running.store(false, Ordering::Relaxed);
        let val: u64 = 1;
        unsafe {
            libc::write(
                self.refresh_wakeup_fd.as_raw_fd(),
                &val as *const u64 as *const libc::c_void,
                std::mem::size_of::<u64>(),
            );
        }
        if let Ok(mut child) = self.child.lock() {
            let pid = child.id() as i32;
            if pid > 0 {
                unsafe {
                    libc::kill(-pid, libc::SIGTERM);
                }
                for _ in 0..20 {
                    if let Ok(Some(_)) = child.try_wait() {
                        break;
                    }
                    std::thread::sleep(Duration::from_millis(50));
                }
                unsafe {
                    libc::kill(-pid, libc::SIGKILL);
                }
                let _ = child.wait();
            }
        }
        let _ = fs::remove_dir_all(&self.temp_dir);
        debug!("Cleaned up headless labwc session");
    }
}

// =============================================================================
// Pure-Rust Wayland Capture (zwlr_screencopy_v1) + Virtual Input Loop
// =============================================================================

struct ShmSlot {
    width: u32,
    height: u32,
    stride: u32,
    format: wl_shm::Format,
    _file: File,
    mmap: MmapMut,
    pool: wl_shm_pool::WlShmPool,
    buffer: wl_buffer::WlBuffer,
}

impl Drop for ShmSlot {
    fn drop(&mut self) {
        self.buffer.destroy();
        self.pool.destroy();
    }
}

enum FrameStatus {
    Idle,
    Pending,
    Ready { y_invert: bool },
    Failed,
}

struct WlState {
    shm: Option<wl_shm::WlShm>,
    output: Option<wl_output::WlOutput>,
    seat: Option<wl_seat::WlSeat>,
    screencopy_mgr: Option<zwlr_screencopy_manager_v1::ZwlrScreencopyManagerV1>,
    vptr_mgr: Option<zwlr_virtual_pointer_manager_v1::ZwlrVirtualPointerManagerV1>,
    vkbd_mgr: Option<zwp_virtual_keyboard_manager_v1::ZwpVirtualKeyboardManagerV1>,

    active_frame: Option<zwlr_screencopy_frame_v1::ZwlrScreencopyFrameV1>,
    slot: Option<ShmSlot>,
    pending_buf_info: Option<(wl_shm::Format, u32, u32, u32)>,
    frame_damage: Vec<TileRect>,
    frame_y_invert: bool,
    frame_status: FrameStatus,
    use_damage: bool,
    mgr_version: u32,
}

impl WlState {
    fn ensure_slot(
        &mut self,
        qh: &QueueHandle<Self>,
        format: wl_shm::Format,
        width: u32,
        height: u32,
        stride: u32,
    ) -> Result<()> {
        if let Some(s) = &self.slot {
            if s.width == width && s.height == height && s.stride == stride && s.format == format {
                return Ok(());
            }
        }
        let shm = self.shm.as_ref().ok_or_else(|| anyhow!("missing wl_shm"))?;
        let size = (stride as usize) * (height as usize);
        let fd = create_memfd("kagami-shm", size)?;
        let file = unsafe { File::from_raw_fd(fd.as_raw_fd()) };
        std::mem::forget(fd);
        let mmap = unsafe { MmapMut::map_mut(&file)? };
        let pool = shm.create_pool(file.as_fd(), size as i32, qh, ());
        let buffer = pool.create_buffer(
            0,
            width as i32,
            height as i32,
            stride as i32,
            format,
            qh,
            (),
        );
        self.slot = Some(ShmSlot {
            width,
            height,
            stride,
            format,
            _file: file,
            mmap,
            pool,
            buffer,
        });
        Ok(())
    }

    fn issue_copy(
        &mut self,
        frame: &zwlr_screencopy_frame_v1::ZwlrScreencopyFrameV1,
        qh: &QueueHandle<Self>,
    ) {
        if let Some((fmt, w, h, stride)) = self.pending_buf_info.take() {
            if let Err(e) = self.ensure_slot(qh, fmt, w, h, stride) {
                warn!(error = %e, "Failed allocating Wayland SHM buffer");
                self.frame_status = FrameStatus::Failed;
                return;
            }
            if let Some(slot) = &self.slot {
                if self.use_damage && self.mgr_version >= 2 {
                    frame.copy_with_damage(&slot.buffer);
                } else {
                    frame.copy(&slot.buffer);
                }
            }
        }
    }
}

/// Dedicated Wayland connection for ultra-low-latency pointer & keyboard injection.
/// Completely decoupled from `zwlr_screencopy` / SHM memcpy / PNG encoding so mouse flicks
/// and WASD presses flush into `labwc` in < 50 microseconds.
fn run_wayland_input_loop(
    sock_path: PathBuf,
    running: Arc<AtomicBool>,
    input_rx: std_mpsc::Receiver<InputEvent>,
) -> Result<()> {
    let stream = UnixStream::connect(&sock_path)
        .with_context(|| format!("input connect to Wayland socket {}", sock_path.display()))?;
    let conn = Connection::from_socket(stream)?;
    let mut queue = conn.new_event_queue::<WlState>();
    let qh = queue.handle();

    let mut state = WlState {
        shm: None,
        output: None,
        seat: None,
        screencopy_mgr: None,
        vptr_mgr: None,
        vkbd_mgr: None,
        active_frame: None,
        slot: None,
        pending_buf_info: None,
        frame_damage: Vec::new(),
        frame_y_invert: false,
        frame_status: FrameStatus::Idle,
        use_damage: false,
        mgr_version: 1,
    };

    let display = conn.display();
    let _registry = display.get_registry(&qh, ());
    queue.roundtrip(&mut state)?;
    queue.roundtrip(&mut state)?;

    let output = state.output.clone();
    let vptr: Option<zwlr_virtual_pointer_v1::ZwlrVirtualPointerV1> =
        state.vptr_mgr.as_ref().map(|mgr| {
            mgr.create_virtual_pointer_with_output(state.seat.as_ref(), output.as_ref(), &qh, ())
        });

    let vkbd: Option<zwp_virtual_keyboard_v1::ZwpVirtualKeyboardV1> =
        match (&state.vkbd_mgr, &state.seat) {
            (Some(mgr), Some(seat)) => {
                let kb = mgr.create_virtual_keyboard(seat, &qh, ());
                if let Ok(keymap_bytes) = compile_us_xkb_keymap() {
                    if let Ok(fd) = create_memfd("kagami-keymap", keymap_bytes.len()) {
                        let mut f = unsafe { File::from_raw_fd(fd.as_raw_fd()) };
                        std::mem::forget(fd);
                        let _ = f.write_all(&keymap_bytes);
                        kb.keymap(
                            wl_keyboard::KeymapFormat::XkbV1 as u32,
                            f.as_fd(),
                            keymap_bytes.len() as u32,
                        );
                    }
                }
                Some(kb)
            }
            _ => None,
        };
    conn.flush()?;

    let epoch = Instant::now();
    let mut mods_depressed: u32 = 0;
    let mut batch: Vec<InputEvent> = Vec::with_capacity(32);
    let mut last_btn_press: Option<(u8, Instant)> = None;
    let mut last_key_press: Option<(u16, Instant)> = None;
    let mut last_abs_pos: Option<(f32, f32)> = None;

    while running.load(Ordering::Relaxed) {
        let first = match input_rx.recv_timeout(Duration::from_millis(150)) {
            Ok(ev) => ev,
            Err(std_mpsc::RecvTimeoutError::Timeout) => continue,
            Err(std_mpsc::RecvTimeoutError::Disconnected) => break,
        };
        batch.clear();
        batch.push(first);
        while let Ok(ev) = input_rx.try_recv() {
            // Coalesce consecutive mouse moves so Wayland never queues stale pointer frames
            match (batch.last_mut(), &ev) {
                (
                    Some(InputEvent::MouseMoveRelative { dx, dy }),
                    InputEvent::MouseMoveRelative { dx: ndx, dy: ndy },
                ) => {
                    *dx += *ndx;
                    *dy += *ndy;
                }
                (
                    Some(InputEvent::MouseMove { x_norm, y_norm }),
                    InputEvent::MouseMove {
                        x_norm: nx,
                        y_norm: ny,
                    },
                ) => {
                    *x_norm = *nx;
                    *y_norm = *ny;
                }
                _ => batch.push(ev),
            }
        }
        for ev in batch.drain(..) {
            match &ev {
                InputEvent::MouseMove { x_norm, y_norm } => {
                    last_abs_pos = Some((*x_norm, *y_norm));
                    let ts_ms = epoch.elapsed().as_millis() as u32;
                    inject_wayland_input(&vptr, &vkbd, &mut mods_depressed, ts_ms, ev);
                }
                InputEvent::MouseButton {
                    button,
                    pressed,
                    x_norm,
                    y_norm,
                } => {
                    if *pressed {
                        // Flush hover position slightly ahead of ButtonPress if cursor jumped so VGUI menus arm hover
                        if *x_norm >= 0.0 && *y_norm >= 0.0 {
                            let moved = match last_abs_pos {
                                Some((lx, ly)) => {
                                    (lx - *x_norm).abs() > 0.002 || (ly - *y_norm).abs() > 0.002
                                }
                                None => true,
                            };
                            last_abs_pos = Some((*x_norm, *y_norm));
                            if moved {
                                if let Some(vp) = &vptr {
                                    let ts_m = epoch.elapsed().as_millis() as u32;
                                    let x = (x_norm.clamp(0.0, 1.0) * 10000.0) as u32;
                                    let y = (y_norm.clamp(0.0, 1.0) * 10000.0) as u32;
                                    vp.motion_absolute(ts_m, x, y, 10000, 10000);
                                    vp.frame();
                                    let _ = conn.flush();
                                    std::thread::sleep(Duration::from_millis(3));
                                }
                            }
                        }
                        let ts_ms = epoch.elapsed().as_millis() as u32;
                        inject_wayland_input(
                            &vptr,
                            &vkbd,
                            &mut mods_depressed,
                            ts_ms,
                            InputEvent::MouseButton {
                                button: *button,
                                pressed: true,
                                x_norm: -1.0,
                                y_norm: -1.0,
                            },
                        );
                        let _ = conn.flush();
                        last_btn_press = Some((*button, Instant::now()));
                    } else {
                        // Guarantee >= 22ms hold (>1 60Hz tick) so fast trackpad taps / coalesced packets
                        // are NEVER swallowed by Source Engine VGUI or Wine!
                        if let Some((b, t0)) = last_btn_press {
                            if b == *button {
                                let min_hold = Duration::from_millis(22);
                                let el = t0.elapsed();
                                if el < min_hold {
                                    std::thread::sleep(min_hold - el);
                                }
                                last_btn_press = None;
                            }
                        }
                        let ts_ms = epoch.elapsed().as_millis() as u32;
                        inject_wayland_input(&vptr, &vkbd, &mut mods_depressed, ts_ms, ev);
                        let _ = conn.flush();
                    }
                }
                InputEvent::KeyEvent {
                    evdev_code,
                    pressed,
                } => {
                    if *pressed {
                        let ts_ms = epoch.elapsed().as_millis() as u32;
                        inject_wayland_input(&vptr, &vkbd, &mut mods_depressed, ts_ms, ev);
                        let _ = conn.flush();
                        last_key_press = Some((*evdev_code, Instant::now()));
                    } else {
                        if let Some((k, t0)) = last_key_press {
                            if k == *evdev_code {
                                let min_hold = Duration::from_millis(18);
                                let el = t0.elapsed();
                                if el < min_hold {
                                    std::thread::sleep(min_hold - el);
                                }
                                last_key_press = None;
                            }
                        }
                        let ts_ms = epoch.elapsed().as_millis() as u32;
                        inject_wayland_input(&vptr, &vkbd, &mut mods_depressed, ts_ms, ev);
                        let _ = conn.flush();
                    }
                }
                _ => {
                    let ts_ms = epoch.elapsed().as_millis() as u32;
                    inject_wayland_input(&vptr, &vkbd, &mut mods_depressed, ts_ms, ev);
                }
            }
        }
        let _ = conn.flush();
    }

    if let Some(v) = vptr {
        v.destroy();
    }
    if let Some(k) = vkbd {
        k.destroy();
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn run_wayland_capture_loop(
    sock_path: PathBuf,
    running: Arc<AtomicBool>,
    force_refresh: Arc<AtomicBool>,
    wakeup_fd: Arc<OwnedFd>,
    raw_frame_tx: std_mpsc::SyncSender<(Bytes, u32, u32, &'static str)>,
    refinement_tx: tokio_mpsc::Sender<VideoFramePacket>,
    frame_counter: Arc<AtomicU64>,
    target_fps: u32,
    still_delay: Duration,
    lossless_enabled: Arc<AtomicBool>,
    cursor_overlay: Arc<AtomicBool>,
    vsync_phase_adjust_us: Arc<AtomicI64>,
) -> Result<()> {
    let stream = UnixStream::connect(&sock_path)
        .with_context(|| format!("connect to headless Wayland socket {}", sock_path.display()))?;
    let conn = Connection::from_socket(stream)?;
    let mut queue = conn.new_event_queue::<WlState>();
    let qh = queue.handle();

    let mut state = WlState {
        shm: None,
        output: None,
        seat: None,
        screencopy_mgr: None,
        vptr_mgr: None,
        vkbd_mgr: None,
        active_frame: None,
        slot: None,
        pending_buf_info: None,
        frame_damage: Vec::new(),
        frame_y_invert: false,
        frame_status: FrameStatus::Idle,
        use_damage: false, // First frame always full immediate copy!
        mgr_version: 1,
    };

    let display = conn.display();
    let _registry = display.get_registry(&qh, ());
    queue.roundtrip(&mut state)?;
    queue.roundtrip(&mut state)?;

    let sc_mgr = state
        .screencopy_mgr
        .clone()
        .ok_or_else(|| anyhow!("compositor lacks zwlr_screencopy_manager_v1"))?;
    let output = state
        .output
        .clone()
        .ok_or_else(|| anyhow!("compositor lacks wl_output"))?;

    conn.flush()?;

    let epoch = Instant::now();
    // Base pacing interval; dynamically nudged by Cross-Host VSync PLL (`vsync_phase_adjust_us`)
    // so frames arrive ~2.0ms before the Apple client's 120Hz/60Hz display VSync scanout.
    let base_interval_us = 850_000i64 / target_fps.max(1) as i64;
    let mut last_frame_sent = Instant::now() - Duration::from_micros(base_interval_us as u64);
    let mut last_cache_update = Instant::now() - Duration::from_secs(1);
    let mut last_frame: Option<(Bytes, u32, u32, &'static str)> = None;
    let mut tile_tracker = TileHybridTracker::new(still_delay.as_millis() as u64);
    let mut logged_shm_format = false;

    // Kick off first immediate screencopy
    let overlay_flag = |c: &AtomicBool| if c.load(Ordering::Relaxed) { 1 } else { 0 };
    state.frame_status = FrameStatus::Pending;
    state.use_damage = false;
    state.frame_damage.clear();
    state.active_frame =
        Some(sc_mgr.capture_output(overlay_flag(&cursor_overlay), &output, &qh, ()));
    conn.flush()?;

    while running.load(Ordering::Relaxed) {
        // 1. If a client just attached or requested a keyframe (PLI) while the screen is still,
        // immediately re-push the cached frame so the hardware encoder emits a fresh IDR frame!
        if force_refresh.swap(false, Ordering::AcqRel) {
            if let Some((data, w, h, fmt)) = &last_frame {
                let _ = raw_frame_tx.try_send((data.clone(), *w, *h, *fmt));
                tile_tracker.invalidate_all(Instant::now());
            }
        }

        // 2. Dispatch pending Wayland events without blocking
        let _ = queue.dispatch_pending(&mut state);

        // 3. Handle completed screencopy frame
        match state.frame_status {
            FrameStatus::Ready { y_invert } => {
                if let Some(f) = state.active_frame.take() {
                    f.destroy();
                }
                state.frame_status = FrameStatus::Idle;
                let damage_rects = std::mem::take(&mut state.frame_damage);

                if let Some(slot) = &state.slot {
                    let (raw, gst_fmt) = extract_frame_zero_swap(slot, y_invert);
                    if !logged_shm_format {
                        logged_shm_format = true;
                        info!(
                            format = ?slot.format,
                            gst_fmt,
                            width = slot.width,
                            height = slot.height,
                            stride = slot.stride,
                            y_invert,
                            "Headless screencopy buffer active (zero-CPU-swap + 64x64 hybrid tiles)"
                        );
                    }
                    let w = slot.width;
                    let h = slot.height;
                    let now = Instant::now();
                    let lossless_on = lossless_enabled.load(Ordering::Relaxed);

                    // 64x64 Dirty-Tile Hybrid Coding driven by compositor Event::Damage rects!
                    if lossless_on {
                        let ready_patches =
                            tile_tracker.observe_frame(&raw, w, h, &damage_rects, now);
                        emit_tile_patches(
                            &ready_patches,
                            &raw,
                            w,
                            h,
                            gst_fmt,
                            epoch,
                            &frame_counter,
                            &refinement_tx,
                        );
                    }

                    // Keep a fresh cached frame (O(1) ref-counted Bytes clone, zero 16MB heap copy!)
                    let cache_due = last_frame.is_none()
                        || now.duration_since(last_cache_update)
                            >= Duration::from_millis(if lossless_on { 120 } else { 500 });
                    if cache_due {
                        last_frame = Some((raw.clone(), w, h, gst_fmt));
                        last_cache_update = now;
                    }

                    // Push into GStreamer VA-API encoder (paced with Cross-Host VSync PLL)
                    let pll_nudge_us = vsync_phase_adjust_us.swap(0, Ordering::AcqRel);
                    let eff_interval_us = (base_interval_us + pll_nudge_us).clamp(2_000, 66_000);
                    if now.duration_since(last_frame_sent)
                        >= Duration::from_micros(eff_interval_us as u64)
                    {
                        last_frame_sent = now;
                        if lossless_on {
                            last_frame = Some((raw.clone(), w, h, gst_fmt));
                            last_cache_update = now;
                        }
                        let _ = raw_frame_tx.try_send((raw, w, h, gst_fmt));
                    }
                }

                // Request next frame using compositor-driven `copy_with_damage`!
                // This sleeps at 0% CPU until the game actually draws a new frame.
                state.frame_status = FrameStatus::Pending;
                state.use_damage = true;
                state.frame_damage.clear();
                state.active_frame =
                    Some(sc_mgr.capture_output(overlay_flag(&cursor_overlay), &output, &qh, ()));
                let _ = conn.flush();
            }
            FrameStatus::Failed => {
                if let Some(f) = state.active_frame.take() {
                    f.destroy();
                }
                state.frame_status = FrameStatus::Pending;
                state.use_damage = false;
                state.frame_damage.clear();
                state.active_frame =
                    Some(sc_mgr.capture_output(overlay_flag(&cursor_overlay), &output, &qh, ()));
                let _ = conn.flush();
            }
            FrameStatus::Idle | FrameStatus::Pending => {}
        }

        // 4. Stillness timer poll for 64x64 hybrid lossless patches when compositor stops emitting damage
        if lossless_enabled.load(Ordering::Relaxed) {
            let ready_patches = tile_tracker.poll_ready_rects(Instant::now());
            if !ready_patches.is_empty() {
                if let Some((data, w, h, fmt)) = &last_frame {
                    emit_tile_patches(
                        &ready_patches,
                        data,
                        *w,
                        *h,
                        fmt,
                        epoch,
                        &frame_counter,
                        &refinement_tx,
                    );
                }
            }
        }

        // 5. Event-driven poll on Wayland socket FD + refresh eventfd (25ms timeout for stillness check)
        let _ = conn.flush();
        if let Some(guard) = queue.prepare_read() {
            let wl_fd = guard.connection_fd().as_raw_fd();
            let ev_fd = wakeup_fd.as_raw_fd();
            let mut fds = [
                libc::pollfd {
                    fd: wl_fd,
                    events: libc::POLLIN,
                    revents: 0,
                },
                libc::pollfd {
                    fd: ev_fd,
                    events: libc::POLLIN,
                    revents: 0,
                },
            ];
            let rc = unsafe { libc::poll(fds.as_mut_ptr(), 2, 25) };
            if rc > 0 && (fds[0].revents & libc::POLLIN) != 0 {
                let _ = guard.read();
            } else {
                drop(guard);
            }
            if rc > 0 && (fds[1].revents & libc::POLLIN) != 0 {
                let mut drain: u64 = 0;
                unsafe {
                    libc::read(
                        ev_fd,
                        &mut drain as *mut u64 as *mut libc::c_void,
                        std::mem::size_of::<u64>(),
                    );
                }
            }
        }
    }

    Ok(())
}

fn inject_wayland_input(
    vptr: &Option<zwlr_virtual_pointer_v1::ZwlrVirtualPointerV1>,
    vkbd: &Option<zwp_virtual_keyboard_v1::ZwpVirtualKeyboardV1>,
    mods_depressed: &mut u32,
    ts_ms: u32,
    ev: InputEvent,
) {
    match ev {
        InputEvent::MouseMove { x_norm, y_norm } => {
            if let Some(vp) = vptr {
                let x = (x_norm.clamp(0.0, 1.0) * 10000.0) as u32;
                let y = (y_norm.clamp(0.0, 1.0) * 10000.0) as u32;
                vp.motion_absolute(ts_ms, x, y, 10000, 10000);
                vp.frame();
            }
        }
        InputEvent::MouseMoveRelative { dx, dy } => {
            if let Some(vp) = vptr {
                vp.motion(ts_ms, dx as f64, dy as f64);
                vp.frame();
            }
        }
        InputEvent::MouseButton {
            button,
            pressed,
            x_norm,
            y_norm,
        } => {
            debug!(
                button,
                pressed, x_norm, y_norm, "Injecting headless virtual pointer button"
            );
            if let Some(vp) = vptr {
                if x_norm >= 0.0 && y_norm >= 0.0 {
                    let x = (x_norm.clamp(0.0, 1.0) * 10000.0) as u32;
                    let y = (y_norm.clamp(0.0, 1.0) * 10000.0) as u32;
                    vp.motion_absolute(ts_ms, x, y, 10000, 10000);
                    vp.frame();
                }
                let btn_code: u32 = match button {
                    1 => 0x110, // BTN_LEFT
                    2 => 0x111, // BTN_RIGHT
                    3 => 0x112, // BTN_MIDDLE
                    4 => 0x113, // BTN_SIDE
                    5 => 0x114, // BTN_EXTRA
                    _ => 0x110,
                };
                let state = if pressed {
                    wl_pointer::ButtonState::Pressed
                } else {
                    wl_pointer::ButtonState::Released
                };
                vp.button(ts_ms, btn_code, state);
                vp.frame();
            }
        }
        InputEvent::MouseScroll { dx, dy } => {
            if let Some(vp) = vptr {
                if dy.abs() > 0.01 {
                    let step = if dy > 0.0 { 1 } else { -1 };
                    vp.axis_discrete(ts_ms, wl_pointer::Axis::VerticalScroll, dy as f64, step);
                }
                if dx.abs() > 0.01 {
                    let step = if dx > 0.0 { 1 } else { -1 };
                    vp.axis_discrete(ts_ms, wl_pointer::Axis::HorizontalScroll, dx as f64, step);
                }
                vp.frame();
            }
        }
        InputEvent::KeyEvent {
            evdev_code,
            pressed,
        } => {
            if let Some(kb) = vkbd {
                kb.key(ts_ms, evdev_code as u32, if pressed { 1 } else { 0 });
                let mod_bit: u32 = match evdev_code {
                    42 | 54 => 1 << 0,   // Shift
                    58 => 1 << 1,        // Caps
                    29 | 97 => 1 << 2,   // Ctrl
                    56 | 100 => 1 << 3,  // Alt
                    125 | 126 => 1 << 6, // Super
                    _ => 0,
                };
                if mod_bit != 0 {
                    if pressed {
                        *mods_depressed |= mod_bit;
                    } else {
                        *mods_depressed &= !mod_bit;
                    }
                    kb.modifiers(*mods_depressed, 0, 0, 0);
                }
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn emit_tile_patches(
    rects: &[TileRect],
    frame: &[u8],
    width: u32,
    height: u32,
    gst_fmt: &str,
    epoch: Instant,
    frame_counter: &Arc<AtomicU64>,
    refinement_tx: &tokio_mpsc::Sender<VideoFramePacket>,
) {
    for &rect in rects {
        let t0 = Instant::now();
        match encode_tile_patch_png(frame, width, height, gst_fmt, rect) {
            Ok(png_bytes) => {
                let enc_us = t0.elapsed().as_micros() as u32;
                let mut flags = FLAG_KEYFRAME | FLAG_STILL_REFINEMENT;
                if rect.is_full_frame(width, height) {
                    flags |= FLAG_FULL_FRAME;
                }
                debug!(
                    rect = ?rect,
                    bytes = png_bytes.len(),
                    encode_ms = enc_us as f32 / 1000.0,
                    "64x64 hybrid tile settled -> emitting lossless PNG patch"
                );
                let pkt = VideoFramePacket {
                    frame_kind: FRAME_KIND_LOSSLESS_PNG,
                    flags,
                    frame_id: frame_counter.fetch_add(1, Ordering::Relaxed),
                    capture_ts_us: epoch.elapsed().as_micros() as u64,
                    encode_us: enc_us,
                    width: width as u16,
                    height: height as u16,
                    rect_x: rect.x as u16,
                    rect_y: rect.y as u16,
                    rect_w: rect.w as u16,
                    rect_h: rect.h as u16,
                    payload: png_bytes,
                };
                let _ = refinement_tx.try_send(pkt);
            }
            Err(e) => warn!(error = %e, rect = ?rect, "64x64 lossless tile PNG encode failed"),
        }
    }
}

/// Copies the Wayland SHM framebuffer using a single SIMD memcpy (zero CPU pixel swap!).
/// Returns `(pixels, gst_format)` where `gst_format` is `"RGBx"` for Xbgr8888/Abgr8888
/// (handled natively in GPU hardware by `vapostproc`) or `"BGRA"` for Xrgb8888/Argb8888.
fn extract_frame_zero_swap(slot: &ShmSlot, y_invert: bool) -> (Bytes, &'static str) {
    let w = slot.width as usize;
    let h = slot.height as usize;
    let stride = slot.stride as usize;
    let src = &slot.mmap[..stride * h];
    let gst_fmt: &'static str = match slot.format {
        wl_shm::Format::Xbgr8888 | wl_shm::Format::Abgr8888 => "RGBx",
        _ => "BGRA",
    };

    if !y_invert && stride == w * 4 {
        return (Bytes::copy_from_slice(src), gst_fmt);
    }

    let mut out = vec![0u8; w * h * 4];
    for y in 0..h {
        let src_y = if y_invert { h - 1 - y } else { y };
        let src_row = &src[src_y * stride..src_y * stride + w * 4];
        let dst_row = &mut out[y * w * 4..(y + 1) * w * 4];
        dst_row.copy_from_slice(src_row);
    }
    (Bytes::from(out), gst_fmt)
}

fn create_memfd(name: &str, size: usize) -> Result<OwnedFd> {
    let cname = std::ffi::CString::new(name)?;
    let fd = unsafe { libc::memfd_create(cname.as_ptr(), libc::MFD_CLOEXEC) };
    if fd < 0 {
        return Err(anyhow!("memfd_create failed"));
    }
    if unsafe { libc::ftruncate(fd, size as libc::off_t) } < 0 {
        unsafe { libc::close(fd) };
        return Err(anyhow!("ftruncate on memfd failed"));
    }
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

fn compile_us_xkb_keymap() -> Result<Bytes> {
    let out = Command::new("xkbcli")
        .args(["compile-keymap", "--layout", "us"])
        .output()
        .context("run xkbcli compile-keymap --layout us")?;
    if !out.status.success() || out.stdout.is_empty() {
        return Err(anyhow!("xkbcli compile-keymap failed"));
    }
    let mut data = out.stdout;
    data.push(0); // NUL-terminated for Wayland XKB keymap
    Ok(Bytes::from(data))
}

fn shell_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\"'\"'"))
}

// =============================================================================
// wayland-client Dispatch implementations
// =============================================================================

impl Dispatch<wl_registry::WlRegistry, ()> for WlState {
    fn event(
        state: &mut Self,
        registry: &wl_registry::WlRegistry,
        event: wl_registry::Event,
        _: &(),
        _: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        if let wl_registry::Event::Global {
            name,
            interface,
            version,
        } = event
        {
            match interface.as_str() {
                "wl_shm" => {
                    state.shm =
                        Some(registry.bind::<wl_shm::WlShm, _, _>(name, version.min(1), qh, ()));
                }
                "wl_output" => {
                    if state.output.is_none() {
                        state.output = Some(registry.bind::<wl_output::WlOutput, _, _>(
                            name,
                            version.min(4),
                            qh,
                            (),
                        ));
                    }
                }
                "wl_seat" => {
                    if state.seat.is_none() {
                        state.seat = Some(registry.bind::<wl_seat::WlSeat, _, _>(
                            name,
                            version.min(7),
                            qh,
                            (),
                        ));
                    }
                }
                "zwlr_screencopy_manager_v1" => {
                    let v = version.min(3);
                    state.mgr_version = v;
                    state.screencopy_mgr = Some(
                        registry.bind::<zwlr_screencopy_manager_v1::ZwlrScreencopyManagerV1, _, _>(
                            name,
                            v,
                            qh,
                            (),
                        ),
                    );
                }
                "zwlr_virtual_pointer_manager_v1" => {
                    state.vptr_mgr = Some(
                        registry
                            .bind::<zwlr_virtual_pointer_manager_v1::ZwlrVirtualPointerManagerV1, _, _>(
                                name,
                                version.min(2),
                                qh,
                                (),
                            ),
                    );
                }
                "zwp_virtual_keyboard_manager_v1" => {
                    state.vkbd_mgr = Some(
                        registry
                            .bind::<zwp_virtual_keyboard_manager_v1::ZwpVirtualKeyboardManagerV1, _, _>(
                                name,
                                version.min(1),
                                qh,
                                (),
                            ),
                    );
                }
                _ => {}
            }
        }
    }
}

impl Dispatch<zwlr_screencopy_frame_v1::ZwlrScreencopyFrameV1, ()> for WlState {
    fn event(
        state: &mut Self,
        frame: &zwlr_screencopy_frame_v1::ZwlrScreencopyFrameV1,
        event: zwlr_screencopy_frame_v1::Event,
        _: &(),
        _: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        match event {
            zwlr_screencopy_frame_v1::Event::Buffer {
                format: WEnum::Value(fmt),
                width,
                height,
                stride,
            } => {
                state.pending_buf_info = Some((fmt, width, height, stride));
                if state.mgr_version < 3 {
                    state.issue_copy(frame, qh);
                }
            }
            zwlr_screencopy_frame_v1::Event::BufferDone => {
                state.issue_copy(frame, qh);
            }
            zwlr_screencopy_frame_v1::Event::Damage {
                x,
                y,
                width,
                height,
            } => {
                if width > 0 && height > 0 {
                    state.frame_damage.push(TileRect {
                        x,
                        y,
                        w: width,
                        h: height,
                    });
                }
            }
            zwlr_screencopy_frame_v1::Event::Flags { flags } => {
                state.frame_y_invert = matches!(
                    flags,
                    WEnum::Value(f) if f.contains(zwlr_screencopy_frame_v1::Flags::YInvert)
                );
            }
            zwlr_screencopy_frame_v1::Event::Ready { .. } => {
                state.frame_status = FrameStatus::Ready {
                    y_invert: state.frame_y_invert,
                };
            }
            zwlr_screencopy_frame_v1::Event::Failed => {
                state.frame_status = FrameStatus::Failed;
            }
            _ => {}
        }
    }
}

wayland_client::delegate_noop!(WlState: ignore wl_shm::WlShm);
wayland_client::delegate_noop!(WlState: ignore wl_shm_pool::WlShmPool);
wayland_client::delegate_noop!(WlState: ignore wl_buffer::WlBuffer);
wayland_client::delegate_noop!(WlState: ignore wl_output::WlOutput);
wayland_client::delegate_noop!(WlState: ignore wl_seat::WlSeat);
wayland_client::delegate_noop!(WlState: ignore zwlr_screencopy_manager_v1::ZwlrScreencopyManagerV1);
wayland_client::delegate_noop!(WlState: ignore zwlr_virtual_pointer_manager_v1::ZwlrVirtualPointerManagerV1);
wayland_client::delegate_noop!(WlState: ignore zwlr_virtual_pointer_v1::ZwlrVirtualPointerV1);
wayland_client::delegate_noop!(WlState: ignore zwp_virtual_keyboard_manager_v1::ZwpVirtualKeyboardManagerV1);
wayland_client::delegate_noop!(WlState: ignore zwp_virtual_keyboard_v1::ZwpVirtualKeyboardV1);
