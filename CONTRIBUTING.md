# Contributing to Kagami

Kagami follows the **Google Rust Style Guide** and the **Google Swift Style Guide** (enforced via `rustfmt`, `clippy -D warnings`, and Apple/Google `swift format`).

## Code Style & Quality Gates

### Rust (`host-rs/`)
- Indentation: **4 spaces**, max line length **100 columns** (`host-rs/rustfmt.toml`).
- Every source file starts with the Apache-2.0 SPDX header (`// Copyright ...` / `// SPDX-License-Identifier: Apache-2.0`) and a module doc comment (`//!`).
- Zero warnings permitted:
  ```bash
  cd host-rs
  cargo fmt --all -- --check
  cargo clippy --all-targets -- -D warnings
  cargo test
  ```
- Benchmark Reed-Solomon GF(2^8) FEC performance:
  ```bash
  cargo run --release -- --bench-fec
  ```

### Swift (`client-apple/`)
- Indentation: **2 spaces**, max line length **100 columns** (`client-apple/.swift-format`, aligned with the Google Swift Style Guide).
- Keep SwiftUI views modular and single-responsibility; avoid force `try!` in production paths.
- Format and verify before pushing:
  ```bash
  cd client-apple
  swift format --in-place --configuration .swift-format --recursive Sources Tests Package.swift
  swift format lint --strict --configuration .swift-format --recursive Sources Tests Package.swift
  swift test
  swift build -c release
  ```

### End-to-End Visual & Metal GPU Verification
Before shipping changes to capture, encoding, transport, or Metal rendering, run the built-in Metal GPU framebuffer verifier (fails with exit code `2` if any stage outputs a black screen):
```bash
.build/release/KagamiMac \
  --host <HOST_IP> --port 48910 \
  --launch amatsutsumi,l4d2 --codec hevc \
  --smoke-seconds 14 --verify-gui \
  --dump-frame /tmp/kagami_verify.png
```
