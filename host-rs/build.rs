// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Compiles native C shims linking directly to system libraries when available on Linux:
//! 1. `csrc/kagami_va_enc.c` -> `libavcodec`, `libavutil`, `libva`, `libva-drm` (32-region VA-API ROI + DMA-BUF encode)
//! 2. `csrc/kagami_compositor.c` -> `wlroots-0.20`, `wayland-server`, `xkbcommon`, `pixman-1` (embedded zero-copy compositor)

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
    println!("cargo:rustc-check-cfg=cfg(has_va_roi_enc)");
    println!("cargo:rustc-check-cfg=cfg(has_embedded_compositor)");

    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));

    // 1. Direct libva + libavcodec 32-region Hardware ROI & DMA-BUF encoder shim
    if let Some(cflags) = pkg_cflags(&["libavcodec", "libavutil", "libva", "libva-drm"]) {
        compile_c_static("csrc/kagami_va_enc.c", "kagami_va_enc", &out_dir, &cflags);
        println!("cargo:rustc-link-lib=dylib=avcodec");
        println!("cargo:rustc-link-lib=dylib=avutil");
        println!("cargo:rustc-link-lib=dylib=va");
        println!("cargo:rustc-link-lib=dylib=va-drm");
        println!("cargo:rustc-cfg=has_va_roi_enc");
    }

    // 2. Embedded wlroots-0.20 zero-copy DMA-BUF + Rootless multi-window compositor shim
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
