// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Compiles native C/C++ hardware shims per target OS:
//! - Linux:
//!   1. `csrc/kagami_va_enc.c` -> `libavcodec`, `libavutil`, `libva`, `libva-drm` (32-region VA-API ROI + DMA-BUF)
//!   2. `csrc/kagami_compositor.c` -> `wlroots-0.20`, `wayland-server`, `xkbcommon`, `pixman-1` (embedded compositor)
//! - Windows:
//!   1. `csrc/kagami_win_host.cpp` -> DXGI Desktop Duplication, D3D11, Win32 SendInput/Clipboard,
//!      WASAPI Loopback, and dynamic FFmpeg 7.x AMF/NVENC/QSV/MF/Opus bridge (supports both MinGW & MSVC).

use std::env;
use std::path::{Path, PathBuf};
use std::process::Command;

fn compile_c_static(src: &str, name: &str, out_dir: &Path, extra_cflags: &[String]) {
    let obj_path = out_dir.join(format!("{name}.o"));
    let lib_path = out_dir.join(format!("lib{name}.a"));

    let mut cc = Command::new("cc");
    cc.args([
        "-O3",
        "-fPIC",
        "-Wall",
        "-Wextra",
        "-Wno-unused-parameter",
        "-c",
        src,
        "-o",
    ])
    .arg(&obj_path);
    for flag in extra_cflags {
        cc.arg(flag);
    }

    let status = cc.status().expect("invoke C compiler");
    assert!(status.success(), "failed compiling {src} (status={status})");

    let ar_status = Command::new("ar")
        .args(["crs"])
        .arg(&lib_path)
        .arg(&obj_path)
        .status()
        .expect("invoke ar");
    assert!(ar_status.success(), "failed archiving {name}");

    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static={name}");
}

fn compile_win_cpp_static(src: &str, name: &str, out_dir: &Path) {
    let target_env = env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();
    if target_env == "msvc" {
        let obj_path = out_dir.join(format!("{name}.obj"));
        let lib_path = out_dir.join(format!("{name}.lib"));
        let status = Command::new("cl.exe")
            .args(["/nologo", "/O2", "/std:c++17", "/EHsc", "/MD", "/c", src])
            .arg(format!("/Fo{}", obj_path.display()))
            .status()
            .expect("invoke cl.exe for Windows C++ host shim");
        assert!(status.success(), "cl.exe failed compiling {src}");

        let lib_status = Command::new("lib.exe")
            .args(["/nologo"])
            .arg(format!("/OUT:{}", lib_path.display()))
            .arg(&obj_path)
            .status()
            .expect("invoke lib.exe");
        assert!(lib_status.success(), "lib.exe failed archiving {name}");
    } else {
        let obj_path = out_dir.join(format!("{name}.o"));
        let lib_path = out_dir.join(format!("lib{name}.a"));
        let cxx = env::var("CXX_x86_64_pc_windows_gnu")
            .ok()
            .unwrap_or_else(|| {
                if cfg!(target_os = "windows") {
                    "g++".to_string()
                } else {
                    "x86_64-w64-mingw32-g++".to_string()
                }
            });
        let ar = env::var("AR_x86_64_pc_windows_gnu")
            .ok()
            .unwrap_or_else(|| {
                if cfg!(target_os = "windows") {
                    "ar".to_string()
                } else {
                    "x86_64-w64-mingw32-ar".to_string()
                }
            });

        let status = Command::new(&cxx)
            .args([
                "-O3",
                "-std=c++17",
                "-Wall",
                "-Wextra",
                "-Wno-unused-parameter",
                "-DWIN32_LEAN_AND_MEAN",
                "-DNOMINMAX",
                "-c",
                src,
                "-o",
            ])
            .arg(&obj_path)
            .status()
            .unwrap_or_else(|e| panic!("invoke C++ compiler '{cxx}': {e}"));
        assert!(status.success(), "{cxx} failed compiling {src}");

        let ar_status = Command::new(&ar)
            .args(["crs"])
            .arg(&lib_path)
            .arg(&obj_path)
            .status()
            .unwrap_or_else(|e| panic!("invoke archiver '{ar}': {e}"));
        assert!(ar_status.success(), "{ar} failed archiving {name}");
    }

    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static={name}");
    if target_env != "msvc" {
        // Link libstdc++ statically AFTER libkagami_win_host.a so kagami-host.exe is 100% standalone
        println!("cargo:rustc-link-lib=static=stdc++");
    }
    for sys_lib in [
        "d3d11", "dxgi", "gdi32", "user32", "ole32", "uuid", "avrt", "setupapi", "advapi32",
    ] {
        println!("cargo:rustc-link-lib=dylib={sys_lib}");
    }
}

fn pkg_cflags(pkgs: &[&str]) -> Option<Vec<String>> {
    let ok = Command::new("pkg-config")
        .arg("--exists")
        .args(pkgs)
        .status()
        .map(|s| s.success())
        .unwrap_or(false);
    if !ok {
        return None;
    }
    let out = Command::new("pkg-config")
        .arg("--cflags")
        .args(pkgs)
        .output()
        .ok()?;
    Some(
        String::from_utf8_lossy(&out.stdout)
            .split_whitespace()
            .map(ToOwned::to_owned)
            .collect(),
    )
}

fn main() {
    println!("cargo:rerun-if-changed=csrc/kagami_va_enc.c");
    println!("cargo:rerun-if-changed=csrc/kagami_compositor.c");
    println!("cargo:rerun-if-changed=csrc/kagami_win_host.cpp");
    println!("cargo:rustc-check-cfg=cfg(has_va_roi_enc)");
    println!("cargo:rustc-check-cfg=cfg(has_embedded_compositor)");

    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();

    if target_os == "windows" {
        compile_win_cpp_static("csrc/kagami_win_host.cpp", "kagami_win_host", &out_dir);
        return;
    }

    if target_os != "linux" {
        return;
    }

    // 1. Direct libva + libavcodec 32-region Hardware ROI & DMA-BUF encoder shim (Linux)
    if let Some(cflags) = pkg_cflags(&["libavcodec", "libavutil", "libva", "libva-drm"]) {
        compile_c_static("csrc/kagami_va_enc.c", "kagami_va_enc", &out_dir, &cflags);
        println!("cargo:rustc-link-lib=dylib=avcodec");
        println!("cargo:rustc-link-lib=dylib=avutil");
        println!("cargo:rustc-link-lib=dylib=va");
        println!("cargo:rustc-link-lib=dylib=va-drm");
        println!("cargo:rustc-cfg=has_va_roi_enc");
    }

    // 2. Embedded wlroots-0.20 zero-copy DMA-BUF + Rootless multi-window compositor shim (Linux)
    if let Some(mut cflags) =
        pkg_cflags(&["wlroots-0.20", "wayland-server", "xkbcommon", "pixman-1"])
    {
        let xdg_xml = "/usr/share/wayland-protocols/stable/xdg-shell/xdg-shell.xml";
        let xdg_hdr = out_dir.join("xdg-shell-protocol.h");
        let scanner_ok = Path::new(xdg_xml).exists()
            && Command::new("wayland-scanner")
                .args(["server-header", xdg_xml])
                .arg(&xdg_hdr)
                .status()
                .map(|s| s.success())
                .unwrap_or(false);

        if scanner_ok {
            cflags.push(format!("-I{}", out_dir.display()));
            compile_c_static(
                "csrc/kagami_compositor.c",
                "kagami_compositor",
                &out_dir,
                &cflags,
            );
            println!("cargo:rustc-link-lib=dylib=wlroots-0.20");
            println!("cargo:rustc-link-lib=dylib=wayland-server");
            println!("cargo:rustc-link-lib=dylib=xkbcommon");
            println!("cargo:rustc-link-lib=dylib=pixman-1");
            println!("cargo:rustc-cfg=has_embedded_compositor");
        }
    }
}
