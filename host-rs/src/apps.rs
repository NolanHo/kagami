// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Application catalog discovery (`~/.config/kagami/apps.toml`, `~/galgame`, Steam).

use serde::Deserialize;
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use tracing::{info, warn};

use crate::protocol::AppEntry;

#[derive(Debug, Clone)]
pub enum AppLaunchKind {
    BuiltinTest,
    HeadlessDesktop,
    LiveDesktopPortal,
    HeadlessCommand {
        command: String,
        args: Vec<String>,
        working_dir: Option<PathBuf>,
        env: HashMap<String, String>,
    },
}

#[derive(Debug, Clone)]
pub struct AppSpec {
    pub entry: AppEntry,
    pub launch: AppLaunchKind,
}

#[derive(Debug, Deserialize)]
struct AppsTomlFile {
    #[serde(default)]
    apps: Vec<TomlAppEntry>,
}

#[derive(Debug, Deserialize)]
struct TomlAppEntry {
    id: String,
    name: String,
    #[serde(default = "default_category")]
    category: String,
    #[serde(default)]
    description: String,
    command: String,
    #[serde(default)]
    args: Vec<String>,
    working_dir: Option<String>,
    #[serde(default = "default_w")]
    default_width: u16,
    #[serde(default = "default_h")]
    default_height: u16,
    #[serde(default)]
    env: HashMap<String, String>,
}

fn default_category() -> String {
    "Game".to_string()
}
fn default_w() -> u16 {
    1280
}
fn default_h() -> u16 {
    720
}

pub fn discover_apps(config_dir: &Path) -> Vec<AppSpec> {
    let mut specs: Vec<AppSpec> = Vec::new();
    let mut seen_ids = std::collections::HashSet::<String>::new();

    // 0. Desktop streaming modes (Headless Linux Desktop + Live KDE Desktop)
    if seen_ids.insert("desktop".to_string()) {
        specs.push(AppSpec {
            entry: AppEntry {
                id: "desktop".to_string(),
                name: "Linux 独立桌面".to_string(),
                category: "Desktop".to_string(),
                description: "零弹窗秒开无头桌面（右键打开 Dolphin / Kitty / Ardia / Alt+Space 启动器，合盖可用）".to_string(),
                default_width: 1600,
                default_height: 900,
            },
            launch: AppLaunchKind::HeadlessDesktop,
        });
    }
    if seen_ids.insert("live-desktop".to_string()) {
        specs.push(AppSpec {
            entry: AppEntry {
                id: "live-desktop".to_string(),
                name: "KDE 实体桌面".to_string(),
                category: "Desktop".to_string(),
                description:
                    "实时串流主机当前 KDE Plasma 屏幕（首次需在主机点一次授权，后续免弹窗自动记住）"
                        .to_string(),
                default_width: 1920,
                default_height: 1080,
            },
            launch: AppLaunchKind::LiveDesktopPortal,
        });
    }

    // 1. User-configured apps in ~/.config/kagami/apps.toml
    let apps_toml = config_dir.join("apps.toml");
    ensure_sample_apps_toml(&apps_toml);
    if let Ok(raw) = fs::read_to_string(&apps_toml) {
        match toml::from_str::<AppsTomlFile>(&raw) {
            Ok(parsed) => {
                for a in parsed.apps {
                    if seen_ids.insert(a.id.clone()) {
                        let cmd = expand_tilde(&a.command);
                        let wd = a
                            .working_dir
                            .as_deref()
                            .map(|s| PathBuf::from(expand_tilde(s)));
                        specs.push(AppSpec {
                            entry: AppEntry {
                                id: a.id,
                                name: a.name,
                                category: a.category,
                                description: a.description,
                                default_width: a.default_width,
                                default_height: a.default_height,
                            },
                            launch: AppLaunchKind::HeadlessCommand {
                                command: cmd,
                                args: a.args,
                                working_dir: wd,
                                env: a.env,
                            },
                        });
                    }
                }
            }
            Err(e) => warn!(path = %apps_toml.display(), error = %e, "Failed parsing apps.toml"),
        }
    }

    // 2. Auto-discover ~/galgame/*/launch.sh visual novels
    if let Ok(home) = std::env::var("HOME") {
        let gal_root = PathBuf::from(&home).join("galgame");
        if let Ok(entries) = fs::read_dir(&gal_root) {
            let mut dirs: Vec<PathBuf> = entries
                .filter_map(|e| e.ok().map(|x| x.path()))
                .filter(|p| p.is_dir())
                .collect();
            dirs.sort();
            for dir in dirs {
                let folder_name = match dir.file_name().and_then(|n| n.to_str()) {
                    Some(n) if !n.starts_with('_') && !n.starts_with('.') => n.to_string(),
                    _ => continue,
                };
                let launch = dir.join("launch.sh");
                if !launch.exists() {
                    continue;
                }
                let id = folder_name.to_lowercase().replace(' ', "-");
                if !seen_ids.insert(id.clone()) {
                    continue;
                }
                let display_name = if id == "amatsutsumi" {
                    "Amatsutsumi (天津罪 英文版)".to_string()
                } else {
                    folder_name.clone()
                };
                specs.push(AppSpec {
                    entry: AppEntry {
                        id,
                        name: display_name,
                        category: "Galgame".to_string(),
                        description: "Auto-discovered from ~/galgame (Headless Wine)".to_string(),
                        default_width: 1280,
                        default_height: 720,
                    },
                    launch: AppLaunchKind::HeadlessCommand {
                        command: launch.to_string_lossy().to_string(),
                        args: vec![],
                        working_dir: Some(dir),
                        env: HashMap::new(),
                    },
                });
            }
        }
    }

    // 2b. Auto-discover Steam Native Left 4 Dead 2 (AppID 550)
    if let Ok(home) = std::env::var("HOME") {
        let l4d2_dir =
            PathBuf::from(&home).join(".local/share/Steam/steamapps/common/Left 4 Dead 2");
        let hl2_sh = l4d2_dir.join("hl2.sh");
        if hl2_sh.exists() && seen_ids.insert("l4d2".to_string()) {
            let scout_rt = PathBuf::from(&home).join(
                ".local/share/Steam/steamapps/common/SteamLinuxRuntime/run-in-scout-on-soldier",
            );
            let launch_inner = if scout_rt.exists() {
                format!(
                    "exec {} -- {} -game left4dead2 -steam -novid -vulkan -windowed -noborder -w {{width}} -h {{height}} +engine_no_focus_sleep 0 +snd_mute_losefocus 0 +snd_surround_speakers 0 +mat_vsync 0 +fps_max 120 +m_rawinput 1",
                    shell_quote_arg(&scout_rt.to_string_lossy()),
                    shell_quote_arg(&hl2_sh.to_string_lossy()),
                )
            } else {
                format!(
                    "exec {} -game left4dead2 -steam -novid -vulkan -windowed -noborder -w {{width}} -h {{height}} +engine_no_focus_sleep 0 +snd_mute_losefocus 0 +snd_surround_speakers 0 +mat_vsync 0 +fps_max 120 +m_rawinput 1",
                    shell_quote_arg(&hl2_sh.to_string_lossy()),
                )
            };
            // Ensure Steam IPC is available even if user closed Steam Big Picture or hasn't opened KDE Steam
            let l4d2_wrapper = format!(
                concat!(
                    "if ! pgrep -u \"$USER\" -x steamwebhelper >/dev/null 2>&1; then ",
                    "/usr/bin/steam -silent -nochatui -nofriendsui >/dev/null 2>&1 & ",
                    "for _ in $(seq 1 60); do ",
                    "pgrep -u \"$USER\" -x steamwebhelper >/dev/null 2>&1 && break; ",
                    "sleep 0.25; ",
                    "done; ",
                    "sleep 2.5; ",
                    "fi; ",
                    "{}"
                ),
                launch_inner
            );
            let mut env = HashMap::new();
            env.insert("SteamAppId".into(), "550".into());
            env.insert("SteamGameId".into(), "550".into());
            env.insert("SDL_VIDEO_WINDOW_POS".into(), "0,0".into());
            specs.push(AppSpec {
                entry: AppEntry {
                    id: "l4d2".to_string(),
                    name: "Left 4 Dead 2".to_string(),
                    category: "FPS".to_string(),
                    description: "原生 Linux Vulkan + 16Mbps 低延迟流（自动保障 Steam 后台就绪；进游戏按 ⌘G 锁鼠，⌘F 全屏，⌘I 状态条）".to_string(),
                    default_width: 1600,
                    default_height: 900,
                },
                launch: AppLaunchKind::HeadlessCommand {
                    command: "/usr/bin/bash".to_string(),
                    args: vec!["-lc".to_string(), l4d2_wrapper],
                    working_dir: Some(l4d2_dir),
                    env,
                },
            });
        }
    }

    // 3. Auto-add Steam (Big Picture) if installed.
    // Steam is single-instance per user: if an idle Steam is already running on KDE (:0),
    // gracefully hand it over so Big Picture renders inside this headless labwc session
    // instead of silently forwarding to KDE and leaving a blank headless screen!
    if Path::new("/usr/bin/steam").exists() && seen_ids.insert("steam".to_string()) {
        let takeover_cmd = concat!(
            "if pgrep -u \"$USER\" -x steam >/dev/null 2>&1; then ",
            "/usr/bin/steam -shutdown >/dev/null 2>&1 || true; ",
            "for _ in $(seq 1 15); do pgrep -u \"$USER\" -x steam >/dev/null 2>&1 || break; sleep 0.2; done; ",
            "if pgrep -u \"$USER\" -x steam >/dev/null 2>&1; then ",
            "pkill -9 -u \"$USER\" -x steam 2>/dev/null || true; ",
            "pkill -9 -u \"$USER\" -x steamwebhelper 2>/dev/null || true; ",
            "sleep 0.5; ",
            "fi; ",
            "fi; ",
            "rm -f \"$HOME/.steampid\" \"$HOME/.steam/steam.pid\" 2>/dev/null || true; ",
            "exec /usr/bin/steam -tenfoot -fulldesktopres"
        );
        specs.push(AppSpec {
            entry: AppEntry {
                id: "steam".to_string(),
                name: "Steam 大屏幕".to_string(),
                category: "Launcher".to_string(),
                description: "自动接管后台 Steam 并在无头窗口启动 Big Picture（可浏览并启动 Steam 库内所有游戏）".to_string(),
                default_width: 1600,
                default_height: 900,
            },
            launch: AppLaunchKind::HeadlessCommand {
                command: "/usr/bin/bash".to_string(),
                args: vec!["-lc".to_string(), takeover_cmd.to_string()],
                working_dir: None,
                env: HashMap::new(),
            },
        });
    }

    // 4. Built-in diagnostic scene (always available, zero GUI dependencies)
    if seen_ids.insert("test".to_string()) {
        specs.push(AppSpec {
            entry: AppEntry {
                id: "test".to_string(),
                name: "Kagami Visual Novel & Strategy Test".to_string(),
                category: "Diagnostic".to_string(),
                description: "60fps VA-API + Progressive Lossless PNG text sharpening benchmark"
                    .to_string(),
                default_width: 1280,
                default_height: 720,
            },
            launch: AppLaunchKind::BuiltinTest,
        });
    }

    info!(count = specs.len(), "Discovered Kagami app catalog");
    specs
}

fn ensure_sample_apps_toml(path: &Path) {
    if path.exists() {
        return;
    }
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let sample = r#"# Kagami Host Application Catalog (~/.config/kagami/apps.toml)
# Games under ~/galgame/*/launch.sh are automatically discovered too.
#
# Example entry (uncomment to add custom games or Steam AppIDs directly):
# [[apps]]
# id = "l4d2"
# name = "Left 4 Dead 2"
# category = "FPS"
# description = "Direct launch via Steam"
# command = "/usr/bin/steam"
# args = ["-applaunch", "550"]
# default_width = 1920
# default_height = 1080
"#;
    let _ = fs::write(path, sample);
}

fn shell_quote_arg(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\"'\"'"))
}

fn expand_tilde(s: &str) -> String {
    if let Some(rest) = s.strip_prefix("~/") {
        if let Ok(home) = std::env::var("HOME") {
            return format!("{home}/{rest}");
        }
    }
    s.to_string()
}
