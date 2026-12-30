// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Frame stillness detector and fast lossless PNG encoding helpers.

use anyhow::Result;
use bytes::Bytes;
use std::time::{Duration, Instant};

/// Fast stillness detector & Progressive Lossless Text Sharpening refiner.
///
/// While frames are moving, hardware H.264/HEVC handles smooth 60 fps delivery.
/// Once pixel content remains unchanged for `still_delay`, this refiner triggers
/// a single pixel-perfect lossless PNG frame so small text in visual novels and
/// strategy games snaps free of YUV 4:2:0 chroma blur.
pub struct StillnessRefiner {
    still_delay: Duration,
    last_hash: u64,
    last_change: Instant,
    refined_sent: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StillnessDecision {
    Moving,
    StillPending,
    TriggerLosslessRefinement,
    StillAlreadyRefined,
}

impl StillnessRefiner {
    pub fn new(still_delay_ms: u64) -> Self {
        Self {
            still_delay: Duration::from_millis(still_delay_ms),
            last_hash: 0,
            last_change: Instant::now(),
            refined_sent: false,
        }
    }

    #[allow(dead_code)]
    pub fn reset(&mut self) {
        self.last_hash = 0;
        self.last_change = Instant::now();
        self.refined_sent = false;
    }

    pub fn observe(
        &mut self,
        bgra: &[u8],
        width: u32,
        height: u32,
        enabled: bool,
    ) -> StillnessDecision {
        let h = fast_frame_hash(bgra, width, height);
        if h != self.last_hash {
            self.last_hash = h;
            self.last_change = Instant::now();
            self.refined_sent = false;
            return StillnessDecision::Moving;
        }
        if !enabled {
            return StillnessDecision::StillPending;
        }
        if self.refined_sent {
            return StillnessDecision::StillAlreadyRefined;
        }
        if self.last_change.elapsed() >= self.still_delay {
            self.refined_sent = true;
            return StillnessDecision::TriggerLosslessRefinement;
        }
        StillnessDecision::StillPending
    }
}

/// Computes a fast 64-bit FNV-1a hash over a BGRA frame (< 0.25 ms for 1280x720).
/// Samples every 4th pixel globally plus every 2nd pixel in the bottom 30%
/// (dialogue box region in visual novels) so even a single character change is caught.
pub fn fast_frame_hash(bgra: &[u8], width: u32, height: u32) -> u64 {
    const FNV_OFFSET: u64 = 0xcbf29ce484222325;
    const FNV_PRIME: u64 = 0x00000100000001B3;

    let mut hash = FNV_OFFSET ^ ((width as u64) << 32) ^ (height as u64);
    let total_pixels = (width as usize) * (height as usize);
    if bgra.len() < total_pixels * 4 {
        return hash;
    }

    let dialogue_start_row = (height as usize * 70) / 100;
    let row_bytes = width as usize * 4;

    for y in 0..(height as usize) {
        let row = &bgra[y * row_bytes..(y + 1) * row_bytes];
        let step_px = if y >= dialogue_start_row { 2 } else { 4 };
        let mut x = 0usize;
        while x < width as usize {
            let off = x * 4;
            let px = u32::from_ne_bytes([row[off], row[off + 1], row[off + 2], row[off + 3]]);
            hash ^= px as u64;
            hash = hash.wrapping_mul(FNV_PRIME);
            x += step_px;
        }
    }
    hash
}

/// Encodes an opaque BGRA buffer into a fast, pixel-perfect lossless RGB PNG.
pub fn encode_bgra_to_png(bgra: &[u8], width: u32, height: u32) -> Result<Bytes> {
    let pixel_count = (width as usize) * (height as usize);
    let mut rgb = Vec::with_capacity(pixel_count * 3);
    for px in bgra[..pixel_count * 4].as_chunks::<4>().0 {
        rgb.push(px[2]); // R
        rgb.push(px[1]); // G
        rgb.push(px[0]); // B
    }

    let mut out = Vec::with_capacity(pixel_count / 3);
    {
        let mut encoder = png::Encoder::new(&mut out, width, height);
        encoder.set_color(png::ColorType::Rgb);
        encoder.set_depth(png::BitDepth::Eight);
        encoder.set_compression(png::Compression::Fast);
        encoder.set_filter(png::FilterType::Sub);
        let mut writer = encoder.write_header()?;
        writer.write_image_data(&rgb)?;
    }
    Ok(Bytes::from(out))
}
