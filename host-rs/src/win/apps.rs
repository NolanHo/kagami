// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Windows application catalog discovery (`%APPDATA%\Kagami\apps.toml`, Desktop, Steam, native apps).

use serde::Deserialize;
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use tracing::{info, warn};

use crate::protocol::AppEntry;

#[derive(Debug, Clone)]
pub enum AppLaunchKind {
    BuiltinTest,
    LiveDesktopWin,
    WinCommand {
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
    1920
}
fn default_h() -> u16 {
    1080
}

pub fn discover_apps(config_dir: &Path) -> Vec<AppSpec> {
    let mut specs: Vec<AppSpec> = Vec::new();
    let mut seen_ids = std::collections::HashSet::<String>::new();

    // 0. Live Windows Desktop via DXGI Desktop Duplication + WASAPI Opus + 0ms Hardware Cursor
    if seen_ids.insert("desktop".to_string()) {
        specs.push(AppSpec {
            entry: AppEntry {
                id: "desktop".to_string(),
                name: "Windows 实体桌面".to_string(),
                category: "Desktop".to_string(),
                description:
                    "DXGI 桌面零延迟采集 + AMD AMF/NVENC/QSV 硬编 + ST-444 4:4:4 + WASAPI Opus 音频"
                        .to_string(),
                default_width: 1920,
                default_height: 1080,
            },
            launch: AppLaunchKind::LiveDesktopWin,
        });
    }

    // 1. User-configured apps in %APPDATA%\Kagami\apps.toml
    let apps_toml = config_dir.join("apps.toml");
    ensure_sample_apps_toml(&apps_toml);
    if let Ok(raw) = fs::read_to_string(&apps_toml) {
        match toml::from_str::<AppsTomlFile>(&raw) {
            Ok(parsed) => {
                for a in parsed.apps {
                    if seen_ids.insert(a.id.clone()) {
                        specs.push(AppSpec {
                            entry: AppEntry {
                                id: a.id,
                                name: a.name,
                                category: a.category,
                                description: a.description,
                                default_width: a.default_width,
                                default_height: a.default_height,
                            },
                            launch: AppLaunchKind::WinCommand {
                                command: a.command,
                                args: a.args,
                                working_dir: a.working_dir.map(PathBuf::from),
                                env: a.env,
                            },
                        });
                    }
                }
            }
            Err(e) => warn!(path = %apps_toml.display(), error = %e, "Failed parsing apps.toml"),
        }
    }

    // 2. Auto-discover Steam on Windows
    for steam_path in [
        r"C:\Program Files (x86)\Steam\steam.exe",
        r"C:\Program Files\Steam\steam.exe",
        r"D:\Steam\steam.exe",
    ] {
        if Path::new(steam_path).exists() && seen_ids.insert("steam".to_string()) {
            specs.push(AppSpec {
                entry: AppEntry {
                    id: "steam".to_string(),
                    name: "Steam Big Picture".to_string(),
                    category: "Launcher".to_string(),
                    description: "启动 Windows Steam 大屏幕模式（直接畅玩 Windows 原生游戏库）"
                        .to_string(),
                    default_width: 1920,
                    default_height: 1080,
                },
                launch: AppLaunchKind::WinCommand {
                    command: steam_path.to_string(),
                    args: vec!["-tenfoot".to_string()],
                    working_dir: None,
                    env: HashMap::new(),
                },
            });
            break;
        }
    }

    // 3. Built-in Windows Notepad / Terminal (lightweight Cloud App smoke entries)
    if let Ok(local_app) = std::env::var("LOCALAPPDATA") {
        let wt = PathBuf::from(local_app).join(r"Microsoft\WindowsApps\wt.exe");
        if wt.exists() && seen_ids.insert("terminal".to_string()) {
            specs.push(AppSpec {
                entry: AppEntry {
                    id: "terminal".to_string(),
                    name: "Windows Terminal".to_string(),
                    category: "App".to_string(),
                    description: "原生 Windows Terminal（配合 ST-444 4:4:4 清晰无模糊字体）"
                        .to_string(),
                    default_width: 1600,
                    default_height: 900,
                },
                launch: AppLaunchKind::WinCommand {
                    command: wt.to_string_lossy().to_string(),
                    args: vec![],
                    working_dir: None,
                    env: HashMap::new(),
                },
            });
        }
    }

    // 4. Built-in Visual Novel & Strategy diagnostic scene (works 100% headless with no monitor!)
    if seen_ids.insert("test".to_string()) {
        specs.push(AppSpec {
            entry: AppEntry {
                id: "test".to_string(),
                name: "Kagami Visual Novel & Strategy Test".to_string(),
                category: "Diagnostic".to_string(),
                description: "60fps Windows AMF/NVENC/QSV + Scroll-Aware ST-444 4:4:4 diagnostic"
                    .to_string(),
                default_width: 1280,
                default_height: 720,
            },
            launch: AppLaunchKind::BuiltinTest,
        });
    }

    info!(count = specs.len(), "Discovered Windows Kagami app catalog");
    specs
}

fn ensure_sample_apps_toml(path: &Path) {
    if path.exists() {
        return;
    }
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let sample = r#"# Kagami Windows Host Application Catalog (%APPDATA%\Kagami\apps.toml)
#
# Example entry (uncomment to project any Windows game or app):
# [[apps]]
# id = "cyberpunk"
# name = "Cyberpunk 2077"
# category = "Game"
# description = "Launch via Steam AppID"
# command = "C:\\Program Files (x86)\\Steam\\steam.exe"
# args = ["-applaunch", "1091500"]
# default_width = 1920
# default_height = 1080
"#;
    let _ = fs::write(path, sample);
}
