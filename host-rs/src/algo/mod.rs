// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Streaming algorithms for Kagami v0.3.
//!
//! This module implements three core research algorithms decoupled from transport
//! and capture backends so they can be unit-tested, benchmarked, and composed:
//!
//! - [`tile_hybrid`]: 64×64 dirty-tile hybrid coding (lossy hardware video for
//!   motion regions combined with cropped lossless PNG patches for static UI/text).
//! - [`gcc`]: Delay-gradient adaptive bitrate controller (mini-GCC) inspired by
//!   WebRTC's Google Congestion Control.
//! - [`fec`]: Systematic Reed-Solomon erasure coding over GF(2^8) using Cauchy
//!   matrices plus RFC 9221 QUIC Datagram framing and a Wi-Fi loss benchmark.

pub mod fec;
pub mod gcc;
pub mod scheduler;
pub mod st444;
pub mod tile_hybrid;
