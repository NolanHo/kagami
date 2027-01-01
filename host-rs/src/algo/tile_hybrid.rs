// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

#![cfg_attr(target_os = "windows", allow(dead_code))]

//! 64×64 dirty-tile hybrid coder for pixel-perfect static UI/text over 60fps video.
//!
//! Traditional full-frame stillness refinement never triggers when part of the
//! screen animates (e.g. Live2D portraits, water/clouds in strategy games, or
//! animated backgrounds behind a visual-novel text box).
//!
//! [`TileHybridTracker`] partitions the framebuffer into `TILE_SIZE × TILE_SIZE`
//! tiles, consumes compositor damage rectangles (`zwlr_screencopy` damage) when
//! available, hashes only affected tiles, and emits tight cropped lossless PNG
//! patches strictly for regions that have settled for `still_delay`.

use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use bytes::Bytes;
use png::{BitDepth, ColorType, Compression, Encoder, FilterType};

/// Edge length (in pixels) of each hybrid coding tile.
pub const TILE_SIZE: u32 = 64;

/// Maximum number of merged patch rectangles emitted per frame to bound encode latency.
const MAX_PATCHES_PER_FRAME: usize = 4;

/// Axis-aligned pixel rectangle within the full framebuffer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TileRect {
    pub x: u32,
    pub y: u32,
    pub w: u32,
    pub h: u32,
}

impl TileRect {
    /// Returns `true` when this rectangle covers the entire `(width, height)` frame.
    pub fn is_full_frame(&self, width: u32, height: u32) -> bool {
        self.x == 0 && self.y == 0 && self.w == width && self.h == height
    }
}

#[derive(Debug, Clone, Copy)]
struct TileState {
    hash: u64,
    still_since: Instant,
    refined: bool,
    initialized: bool,
}

/// Tracks per-tile pixel stability across frames and computes minimal lossless patch rects.
pub struct TileHybridTracker {
    still_delay: Duration,
    width: u32,
    height: u32,
    cols: usize,
    rows: usize,
    tiles: Vec<TileState>,
}

impl TileHybridTracker {
    /// Creates a new tracker with the given stillness dwell threshold.
    pub fn new(still_delay_ms: u64) -> Self {
        Self {
            still_delay: Duration::from_millis(still_delay_ms.max(40)),
            width: 0,
            height: 0,
            cols: 0,
            rows: 0,
            tiles: Vec::new(),
        }
    }

    /// Marks all tiles as unrefined (e.g. after client re-attach or keyframe refresh).
    pub fn invalidate_all(&mut self, now: Instant) {
        for tile in &mut self.tiles {
            tile.refined = false;
            tile.still_since = now;
        }
    }

    /// Updates tile state from `frame` and returns merged pixel rectangles ready for
    /// lossless PNG refinement.
    ///
    /// When `damage_rects` is non-empty, only tiles intersecting at least one damage
    /// rectangle are re-hashed (`O(dirty_area)`). Passing an empty slice hashes all tiles.
    pub fn observe_frame(
        &mut self,
        frame: &[u8],
        width: u32,
        height: u32,
        damage_rects: &[TileRect],
        now: Instant,
    ) -> Vec<TileRect> {
        let expected_len = (width as usize)
            .saturating_mul(height as usize)
            .saturating_mul(4);
        if width == 0 || height == 0 || frame.len() < expected_len {
            return Vec::new();
        }

        if width != self.width || height != self.height {
            self.reset_grid(width, height, now);
        }

        let full_scan =
            damage_rects.is_empty() || self.tiles.first().map(|t| !t.initialized).unwrap_or(true);

        if full_scan {
            for ty in 0..self.rows {
                for tx in 0..self.cols {
                    self.update_tile(frame, tx, ty, now);
                }
            }
        } else {
            for dmg in damage_rects {
                let x0 = (dmg.x / TILE_SIZE) as usize;
                let y0 = (dmg.y / TILE_SIZE) as usize;
                let x1 = ((dmg.x.saturating_add(dmg.w).saturating_add(TILE_SIZE - 1)) / TILE_SIZE)
                    .min(self.cols as u32) as usize;
                let y1 = ((dmg.y.saturating_add(dmg.h).saturating_add(TILE_SIZE - 1)) / TILE_SIZE)
                    .min(self.rows as u32) as usize;
                for ty in y0..y1 {
                    for tx in x0..x1 {
                        self.update_tile(frame, tx, ty, now);
                    }
                }
            }
        }

        self.collect_ready_rects(now)
    }

    /// Checks whether any previously tracked static tiles have crossed `still_delay`
    /// without requiring a new incoming video frame (used during compositor stillness).
    pub fn poll_ready_rects(&mut self, now: Instant) -> Vec<TileRect> {
        if self.tiles.is_empty() {
            return Vec::new();
        }
        self.collect_ready_rects(now)
    }

    fn reset_grid(&mut self, width: u32, height: u32, now: Instant) {
        self.width = width;
        self.height = height;
        self.cols = width.div_ceil(TILE_SIZE) as usize;
        self.rows = height.div_ceil(TILE_SIZE) as usize;
        self.tiles = vec![
            TileState {
                hash: 0,
                still_since: now,
                refined: false,
                initialized: false,
            };
            self.cols * self.rows
        ];
    }

    fn update_tile(&mut self, frame: &[u8], tx: usize, ty: usize, now: Instant) {
        let idx = ty * self.cols + tx;
        let hash = hash_tile_fnv1a(frame, self.width, self.height, tx, ty);
        let state = &mut self.tiles[idx];
        if !state.initialized || state.hash != hash {
            state.hash = hash;
            state.still_since = now;
            state.refined = false;
            state.initialized = true;
        }
    }

    fn collect_ready_rects(&mut self, now: Instant) -> Vec<TileRect> {
        let total = self.tiles.len();
        if total == 0 {
            return Vec::new();
        }

        let mut ready_mask = vec![false; total];
        let mut ready_count = 0usize;
        for (i, tile) in self.tiles.iter().enumerate() {
            if tile.initialized
                && !tile.refined
                && now.duration_since(tile.still_since) >= self.still_delay
            {
                ready_mask[i] = true;
                ready_count += 1;
            }
        }

        if ready_count == 0 {
            return Vec::new();
        }

        // If >= 60% of the screen settled together, emit a single full-frame lossless PNG.
        if ready_count * 5 >= total * 3 {
            for (i, is_ready) in ready_mask.iter().enumerate() {
                if *is_ready {
                    self.tiles[i].refined = true;
                }
            }
            return vec![TileRect {
                x: 0,
                y: 0,
                w: self.width,
                h: self.height,
            }];
        }

        // Otherwise group connected ready tiles into tight axis-aligned bounding boxes.
        let mut visited = vec![false; total];
        let mut rects = Vec::new();

        for ty in 0..self.rows {
            for tx in 0..self.cols {
                let start = ty * self.cols + tx;
                if !ready_mask[start] || visited[start] {
                    continue;
                }
                let mut stack = vec![(tx, ty)];
                visited[start] = true;
                let (mut min_x, mut max_x) = (tx, tx);
                let (mut min_y, mut max_y) = (ty, ty);

                while let Some((cx, cy)) = stack.pop() {
                    min_x = min_x.min(cx);
                    max_x = max_x.max(cx);
                    min_y = min_y.min(cy);
                    max_y = max_y.max(cy);

                    let neighbors = [
                        (cx.wrapping_sub(1), cy),
                        (cx + 1, cy),
                        (cx, cy.wrapping_sub(1)),
                        (cx, cy + 1),
                    ];
                    for (nx, ny) in neighbors {
                        if nx < self.cols && ny < self.rows {
                            let ni = ny * self.cols + nx;
                            if ready_mask[ni] && !visited[ni] {
                                visited[ni] = true;
                                stack.push((nx, ny));
                            }
                        }
                    }
                }

                // Mark all tiles covered by the merged bounding box as refined.
                for ry in min_y..=max_y {
                    for rx in min_x..=max_x {
                        let ri = ry * self.cols + rx;
                        if ready_mask[ri] {
                            self.tiles[ri].refined = true;
                        }
                    }
                }

                let px = (min_x as u32) * TILE_SIZE;
                let py = (min_y as u32) * TILE_SIZE;
                let px_end = (((max_x as u32) + 1) * TILE_SIZE).min(self.width);
                let py_end = (((max_y as u32) + 1) * TILE_SIZE).min(self.height);
                rects.push(TileRect {
                    x: px,
                    y: py,
                    w: px_end - px,
                    h: py_end - py,
                });
            }
        }

        // Prioritize largest regions first if there are many fragmented islands.
        rects.sort_by_key(|a| std::cmp::Reverse(a.w * a.h));
        rects.truncate(MAX_PATCHES_PER_FRAME);
        rects
    }
}

/// Crops `rect` from a tightly packed 4-byte-per-pixel framebuffer (`"RGBx"` or `"BGRA"`)
/// and encodes it as a fast lossless RGB PNG.
pub fn encode_tile_patch_png(
    frame: &[u8],
    width: u32,
    height: u32,
    gst_format: &str,
    rect: TileRect,
) -> Result<Bytes> {
    if rect.w == 0
        || rect.h == 0
        || rect.x.saturating_add(rect.w) > width
        || rect.y.saturating_add(rect.h) > height
    {
        anyhow::bail!("tile patch rect {rect:?} out of bounds for {width}x{height}");
    }

    let is_rgbx =
        gst_format.eq_ignore_ascii_case("RGBx") || gst_format.eq_ignore_ascii_case("RGBA");
    let full_stride = (width as usize) * 4;
    let mut rgb = Vec::with_capacity((rect.w as usize) * (rect.h as usize) * 3);

    for row in rect.y..(rect.y + rect.h) {
        let row_start = (row as usize) * full_stride + (rect.x as usize) * 4;
        let row_slice = &frame[row_start..row_start + (rect.w as usize) * 4];
        if is_rgbx {
            for px in row_slice.as_chunks::<4>().0 {
                rgb.push(px[0]);
                rgb.push(px[1]);
                rgb.push(px[2]);
            }
        } else {
            // BGRA / BGRx -> RGB
            for px in row_slice.as_chunks::<4>().0 {
                rgb.push(px[2]);
                rgb.push(px[1]);
                rgb.push(px[0]);
            }
        }
    }

    let mut out = Vec::with_capacity(((rect.w * rect.h) as usize) / 2);
    {
        let mut enc = Encoder::new(&mut out, rect.w, rect.h);
        enc.set_color(ColorType::Rgb);
        enc.set_depth(BitDepth::Eight);
        enc.set_compression(Compression::Fast);
        enc.set_filter(FilterType::Sub);
        let mut writer = enc.write_header().context("write tile PNG header")?;
        writer
            .write_image_data(&rgb)
            .context("write tile PNG pixels")?;
    }
    Ok(Bytes::from(out))
}

/// Fast strided FNV-1a hash over a single `64×64` tile (sub-microsecond per tile).
fn hash_tile_fnv1a(frame: &[u8], width: u32, height: u32, tx: usize, ty: usize) -> u64 {
    let x0 = (tx as u32) * TILE_SIZE;
    let y0 = (ty as u32) * TILE_SIZE;
    let x1 = (x0 + TILE_SIZE).min(width);
    let y1 = (y0 + TILE_SIZE).min(height);
    let stride = (width as usize) * 4;

    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    let mut y = y0;
    while y < y1 {
        let row_off = (y as usize) * stride;
        let mut x = x0;
        while x < x1 {
            let off = row_off + (x as usize) * 4;
            let px = u32::from_ne_bytes([frame[off], frame[off + 1], frame[off + 2], 0]);
            h ^= u64::from(px);
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
            x += 2;
        }
        y += 2;
    }
    h
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hybrid_refines_static_textbox_while_top_animates() {
        let (w, h) = (256u32, 256u32); // 4x4 grid of 64x64 tiles
        let mut frame = vec![30u8; (w * h * 4) as usize];
        let mut tracker = TileHybridTracker::new(100);
        let t0 = Instant::now();

        // Initial frame initializes all tiles; nothing ready yet.
        assert!(tracker.observe_frame(&frame, w, h, &[], t0).is_empty());

        // Animate only top-left tile (0..64, 0..64) every 30ms; bottom-right stays static.
        for step in 1..=5u64 {
            let now = t0 + Duration::from_millis(step * 30);
            for y in 0..64usize {
                for x in 0..64usize {
                    let off = (y * (w as usize) + x) * 4;
                    frame[off] = (step as u8).wrapping_mul(40);
                }
            }
            let rects = tracker.observe_frame(
                &frame,
                w,
                h,
                &[TileRect {
                    x: 0,
                    y: 0,
                    w: 64,
                    h: 64,
                }],
                now,
            );
            if step == 4 {
                // At 120ms (>= 100ms), the 15 static tiles (>60%) settle and trigger refinement.
                assert!(!rects.is_empty());
            }
        }
    }

    #[test]
    fn localized_static_island_emits_cropped_patch_not_full_frame() {
        let (w, h) = (256u32, 256u32); // 16 tiles
        let mut frame = vec![0u8; (w * h * 4) as usize];
        let mut tracker = TileHybridTracker::new(100);
        let t0 = Instant::now();

        assert!(tracker.observe_frame(&frame, w, h, &[], t0).is_empty());

        // Keep 12 tiles animating; only the 4 bottom-row tiles (y=192..256) stay static!
        let mut emitted = Vec::new();
        for step in 1..=5u64 {
            let now = t0 + Duration::from_millis(step * 30);
            for y in 0..192usize {
                for x in 0..256usize {
                    let off = (y * (w as usize) + x) * 4;
                    frame[off] = (step as u8).wrapping_mul(31);
                }
            }
            let r = tracker.observe_frame(&frame, w, h, &[], now);
            if !r.is_empty() {
                emitted = r;
                break;
            }
        }

        assert_eq!(emitted.len(), 1);
        assert_eq!(
            emitted[0],
            TileRect {
                x: 0,
                y: 192,
                w: 256,
                h: 64
            }
        );

        let png_bytes = encode_tile_patch_png(&frame, w, h, "RGBx", emitted[0]).unwrap();
        assert!(png_bytes.starts_with(b"\x89PNG"));
    }
}
