// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Compiles the zero-dependency C shim (`csrc/kagami_va_enc.c`) linking directly to
//! system `libavcodec`, `libavutil`, `libva`, and `libva-drm` when available on Linux.

use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=csrc/kagami_va_enc.c");
    println!("cargo:rustc-check-cfg=cfg(has_va_roi_enc)");

    let has_libs = Command::new("pkg-config")
        .args(["--exists", "libavcodec", "libavutil", "libva", "libva-drm"])
        .status()
        .map(|s| s.success())
        .unwrap_or(false);

    if !has_libs {
        return;
    }

    let cflags_out = Command::new("pkg-config")
        .args(["--cflags", "libavcodec", "libavutil", "libva", "libva-drm"])
        .output()
        .expect("pkg-config --cflags");
    let cflags = String::from_utf8_lossy(&cflags_out.stdout);

    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let obj_path = out_dir.join("kagami_va_enc.o");
    let lib_path = out_dir.join("libkagami_va_enc.a");

    let mut cc = Command::new("cc");
    cc.args([
        "-O3",
        "-fPIC",
        "-Wall",
        "-Wextra",
        "-Wno-unused-parameter",
        "-c",
        "csrc/kagami_va_enc.c",
        "-o",
    ])
    .arg(&obj_path);
    for flag in cflags.split_whitespace() {
        cc.arg(flag);
    }

    let status = cc.status().expect("invoke C compiler for kagami_va_enc.c");
    assert!(
        status.success(),
        "failed compiling csrc/kagami_va_enc.c (status={status})"
    );

    let ar_status = Command::new("ar")
        .args(["crs"])
        .arg(&lib_path)
        .arg(&obj_path)
        .status()
        .expect("invoke ar for libkagami_va_enc.a");
    assert!(ar_status.success(), "failed archiving libkagami_va_enc.a");

    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static=kagami_va_enc");
    println!("cargo:rustc-link-lib=dylib=avcodec");
    println!("cargo:rustc-link-lib=dylib=avutil");
    println!("cargo:rustc-link-lib=dylib=va");
    println!("cargo:rustc-link-lib=dylib=va-drm");
    println!("cargo:rustc-cfg=has_va_roi_enc");
}
