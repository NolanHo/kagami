// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! **ST-444 (Selective Tile 4:4:4 Chroma-Boost) + Real-Time Content-Aware ROI Classifier**.
//!
//! Consumer hardware video encoders (AMD VCN, Intel QSV, older NVENC) encode video in
//! **YUV 4:2:0**, halving horizontal and vertical chroma resolution. While imperceptible
//! on 3D textures and natural motion, 4:2:0 chroma subsampling visibly blurs small colored
//! UI fonts, dark-mode syntax highlighting, and CJK visual-novel subtitles.
//!
//! Unlike Microsoft RDP's AVC444v2 (which encodes a *second full-screen* chroma stream),
//! Kagami's **ST-444** solves this with two tightly coupled mechanisms:
//! 1. **Real-Time 64×64 Content Classifier**: Measures sharp luma edge density, chroma
//!    step energy, and coarse palette compactness over dirty tiles (`O(dirty_area)`),
//!    separating `ActiveTextUi` tiles from `NaturalMotion` tiles.
//! 2. **Dual-Layer Coding**:
//!    - Merges `ActiveTextUi` tiles into up to **32 VA-API hardware ROI boxes**
//!      (`VAEncMiscParameterTypeROI`, `ΔQP ≈ -14`) so the 4:2:0 hardware encoder preserves
//!      razor-sharp full-resolution luma (`Y`) even during 60/120fps scrolling.
//!    - Encodes **only** the `ActiveTextUi` tiles' full-resolution BT.709 `(Cb, Cr)` chroma
//!      using a sub-millisecond QOI-inspired Palette/RLE/Delta coder (`FRAME_KIND_ST444_CHROMA`).
//!      The Apple Metal client fuses ROI-protected `Y` + ST-444 `(Cb, Cr)` back into exact
//!      4:4:4 RGB in a single fragment-shader pass (<0.05 ms on Apple Silicon).

use std::time::Instant;

use anyhow::{bail, Result};
use bytes::{BufMut, Bytes, BytesMut};

use crate::algo::tile_hybrid::{TileRect, TILE_SIZE};
use crate::va_enc::{VaRoiBox, VaRoiEncoder};

/// Maximum number of hardware VA-API ROI bounding boxes (AMD VCN 4.0 silicon limit).
pub const MAX_HARDWARE_ROI_BOXES: usize = 32;

/// Maximum per-frame ST-444 chroma payload budget so QUIC RTT stays flat (<5 ms).
pub const MAX_ST444_PAYLOAD_BYTES: usize = 180 * 1024;

/// Maximum ST-444 tiles emitted in a single frame.
const MAX_ST444_TILES_PER_FRAME: usize = 240;

/// Content classification of a single `64×64` screen tile.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TileClass {
    /// 3D scene, CG art, or smooth natural motion (4:2:0 hardware video is optimal).
    NaturalMotion,
    /// High-contrast UI text, code, dialogue box, or colored vector borders needing 4:4:4 + ROI.
    ActiveTextUi,
}

/// Output of classifying one video frame into semantic regions.
#[derive(Debug, Clone)]
pub struct FrameContentAnalysis {
    pub text_tiles: Vec<TileRect>,
    pub roi_boxes: Vec<VaRoiBox>,
    pub text_area_ratio: f32,
    /// Detected vertical scroll shift in pixels (positive = content scrolled up, new lines at bottom).
    pub scroll_dy: i16,
    /// `true` when zero tiles changed compared to the previous frame (enables DCV/DeskRT-style 0 Mbps idle skip).
    pub is_frame_static: bool,
}

#[derive(Debug, Clone, Copy)]
struct CachedTileClass {
    hash: u64,
    class: TileClass,
    st444_sent: bool,
}

/// Stateful per-tile content classifier (`O(dirty_area)` per frame) with AnyDesk/Xpra-style
/// vertical scroll detection and Amazon DCV-style zero-bandwidth static frame detection.
pub struct ContentClassifier {
    width: u32,
    height: u32,
    cols: usize,
    rows: usize,
    tiles: Vec<CachedTileClass>,
    prev_row_hashes: Vec<u64>,
    changed_tiles_in_frame: usize,
}

impl Default for ContentClassifier {
    fn default() -> Self {
        Self::new()
    }
}

impl ContentClassifier {
    pub fn new() -> Self {
        Self {
            width: 0,
            height: 0,
            cols: 0,
            rows: 0,
            tiles: Vec::new(),
            prev_row_hashes: Vec::new(),
            changed_tiles_in_frame: 0,
        }
    }

    /// Marks all tiles dirty so the next frame refreshes ST-444 chroma (e.g. on attach/IDR).
    pub fn invalidate_all(&mut self) {
        for t in &mut self.tiles {
            t.st444_sent = false;
        }
        self.prev_row_hashes.clear();
    }

    /// Classifies dirty tiles in `frame` (`RGBx` or `BGRA`) into `ActiveTextUi` vs `NaturalMotion`,
    /// detects vertical scroll shifts (`scroll_dy`) so unchanged scrolled chroma tiles are shifted
    /// in GPU VRAM instead of retransmitted, and detects 100% static idle frames.
    pub fn analyze(
        &mut self,
        frame: &[u8],
        width: u32,
        height: u32,
        is_rgbx: bool,
        damage_rects: &[TileRect],
    ) -> FrameContentAnalysis {
        let expected = (width as usize)
            .saturating_mul(height as usize)
            .saturating_mul(4);
        if width == 0 || height == 0 || frame.len() < expected {
            return FrameContentAnalysis {
                text_tiles: Vec::new(),
                roi_boxes: Vec::new(),
                text_area_ratio: 0.0,
                scroll_dy: 0,
                is_frame_static: false,
            };
        }

        let dims_changed = self.width != width || self.height != height;
        let full_scan = dims_changed || damage_rects.is_empty();
        if dims_changed {
            self.width = width;
            self.height = height;
            self.cols = width.div_ceil(TILE_SIZE) as usize;
            self.rows = height.div_ceil(TILE_SIZE) as usize;
            self.tiles = vec![
                CachedTileClass {
                    hash: 0,
                    class: TileClass::NaturalMotion,
                    st444_sent: false,
                };
                self.cols * self.rows
            ];
            self.prev_row_hashes.clear();
        }

        // Fast row-signature hashing (~0.12ms at 1080p) for scroll detection & static skip
        let cur_row_hashes = compute_row_signatures(frame, width, height, is_rgbx);
        let scroll_dy = if !dims_changed && self.prev_row_hashes.len() == cur_row_hashes.len() {
            detect_vertical_scroll(&self.prev_row_hashes, &cur_row_hashes)
        } else {
            0
        };
        self.prev_row_hashes = cur_row_hashes;

        // If a vertical scroll occurred, shift cached ST-444 chroma vertically on the client GPU
        // (`MTLBlitCommandEncoder`) and transmit ONLY a tight `|scroll_dy|`-pixel-tall newly
        // revealed edge strip (cutting scrolling chroma traffic by ~5x vs full 64px tile rows!).
        let mut tight_scroll_strip: Option<(u32, u32)> = None;
        if scroll_dy != 0 && self.rows > 2 {
            self.changed_tiles_in_frame = self.tiles.len();
            let strip_h = (scroll_dy.unsigned_abs() as u32).min(height);
            let (strip_y0, strip_y1) = if scroll_dy > 0 {
                // Content shifted UP -> tight newly revealed strip at the bottom edge
                (height - strip_h, height)
            } else {
                // Content shifted DOWN -> tight newly revealed strip at the top edge
                (0, strip_h)
            };
            tight_scroll_strip = Some((strip_y0, strip_y1));

            // All shifted pixels are already present in client VRAM; mark tiles sent and only
            // re-classify rows intersecting the newly revealed edge strip.
            for t in &mut self.tiles {
                t.st444_sent = true;
            }
            let ty_start = (strip_y0 / TILE_SIZE) as usize;
            let ty_end = (strip_y1.saturating_sub(1) / TILE_SIZE) as usize;
            for ty in ty_start..=ty_end.min(self.rows - 1) {
                for tx in 0..self.cols {
                    self.classify_tile(frame, tx, ty, is_rgbx);
                }
            }
        } else {
            self.changed_tiles_in_frame = if dims_changed { self.tiles.len() } else { 0 };
            if full_scan {
                for ty in 0..self.rows {
                    for tx in 0..self.cols {
                        self.classify_tile(frame, tx, ty, is_rgbx);
                    }
                }
            } else {
                for dmg in damage_rects {
                    let x0 = (dmg.x / TILE_SIZE) as usize;
                    let y0 = (dmg.y / TILE_SIZE) as usize;
                    let x1 = ((dmg.x.saturating_add(dmg.w).saturating_add(TILE_SIZE - 1))
                        / TILE_SIZE)
                        .min(self.cols as u32) as usize;
                    let y1 = ((dmg.y.saturating_add(dmg.h).saturating_add(TILE_SIZE - 1))
                        / TILE_SIZE)
                        .min(self.rows as u32) as usize;
                    for ty in y0..y1 {
                        for tx in x0..x1 {
                            self.classify_tile(frame, tx, ty, is_rgbx);
                        }
                    }
                }
            }
        }

        let is_frame_static = !dims_changed && self.changed_tiles_in_frame == 0 && scroll_dy == 0;

        let mut text_mask = vec![false; self.tiles.len()];
        let mut text_tile_total = 0usize;
        let mut dirty_text_tiles = Vec::new();

        for ty in 0..self.rows {
            for tx in 0..self.cols {
                let idx = ty * self.cols + tx;
                if self.tiles[idx].class == TileClass::ActiveTextUi {
                    text_mask[idx] = true;
                    text_tile_total += 1;
                    if tight_scroll_strip.is_none()
                        && !self.tiles[idx].st444_sent
                        && dirty_text_tiles.len() < MAX_ST444_TILES_PER_FRAME
                    {
                        self.tiles[idx].st444_sent = true;
                        let px = (tx as u32) * TILE_SIZE;
                        let py = (ty as u32) * TILE_SIZE;
                        dirty_text_tiles.push(TileRect {
                            x: px,
                            y: py,
                            w: TILE_SIZE.min(self.width - px),
                            h: TILE_SIZE.min(self.height - py),
                        });
                    }
                }
            }
        }

        if let Some((strip_y0, strip_y1)) = tight_scroll_strip {
            let strip_h = strip_y1.saturating_sub(strip_y0);
            if strip_h > 0 {
                let ty_start = (strip_y0 / TILE_SIZE) as usize;
                let ty_end = ((strip_y1 - 1) / TILE_SIZE) as usize;
                for tx in 0..self.cols {
                    let any_text = (ty_start..=ty_end.min(self.rows - 1))
                        .any(|ty| self.tiles[ty * self.cols + tx].class == TileClass::ActiveTextUi);
                    if any_text && dirty_text_tiles.len() < MAX_ST444_TILES_PER_FRAME {
                        let px = (tx as u32) * TILE_SIZE;
                        dirty_text_tiles.push(TileRect {
                            x: px,
                            y: strip_y0,
                            w: TILE_SIZE.min(self.width - px),
                            h: strip_h,
                        });
                    }
                }
            }
        }

        let roi_boxes = merge_mask_to_roi_boxes(&text_mask, self.cols, self.rows, width, height);
        let text_area_ratio = if self.tiles.is_empty() {
            0.0
        } else {
            text_tile_total as f32 / self.tiles.len() as f32
        };

        FrameContentAnalysis {
            text_tiles: dirty_text_tiles,
            roi_boxes,
            text_area_ratio,
            scroll_dy,
            is_frame_static,
        }
    }

    fn classify_tile(&mut self, frame: &[u8], tx: usize, ty: usize, is_rgbx: bool) {
        let x0 = (tx as u32) * TILE_SIZE;
        let y0 = (ty as u32) * TILE_SIZE;
        let x1 = (x0 + TILE_SIZE).min(self.width);
        let y1 = (y0 + TILE_SIZE).min(self.height);
        let stride = (self.width as usize) * 4;

        let mut h: u64 = 0xcbf2_9ce4_8422_2325;
        let mut sharp_luma_edges = 0u32;
        let mut sharp_chroma_edges = 0u32;
        let mut samples = 0u32;
        let mut palette = [u16::MAX; 24];
        let mut palette_len = 0usize;

        let mut y = y0;
        while y < y1 {
            let row = (y as usize) * stride;
            let mut prev_y: i32 = -1;
            let mut prev_rg: i32 = 0;
            let mut prev_bg: i32 = 0;
            let mut x = x0;
            while x < x1 {
                let off = row + (x as usize) * 4;
                let (r, g, b) = if is_rgbx {
                    (frame[off], frame[off + 1], frame[off + 2])
                } else {
                    (frame[off + 2], frame[off + 1], frame[off])
                };

                let px_u32 = u32::from(r) | (u32::from(g) << 8) | (u32::from(b) << 16);
                h ^= u64::from(px_u32);
                h = h.wrapping_mul(0x0000_0100_0000_01b3);

                // Fast integer BT.709 luma approximation
                let luma = (54 * i32::from(r) + 183 * i32::from(g) + 19 * i32::from(b)) >> 8;
                let rg = i32::from(r) - i32::from(g);
                let bg = i32::from(b) - i32::from(g);

                if prev_y >= 0 {
                    if (luma - prev_y).abs() >= 28 {
                        sharp_luma_edges += 1;
                    }
                    if (rg - prev_rg).abs() >= 22 || (bg - prev_bg).abs() >= 22 {
                        sharp_chroma_edges += 1;
                    }
                    samples += 1;
                }
                prev_y = luma;
                prev_rg = rg;
                prev_bg = bg;

                // Track 4-bit-per-channel coarse color palette cardinality
                if palette_len < palette.len() {
                    let q = (u16::from(r >> 4) << 8) | (u16::from(g >> 4) << 4) | u16::from(b >> 4);
                    if !palette[..palette_len].contains(&q) {
                        palette[palette_len] = q;
                        palette_len += 1;
                    }
                }
                x += 2;
            }
            y += 2;
        }

        let idx = ty * self.cols + tx;
        let state = &mut self.tiles[idx];
        if state.hash != h {
            state.hash = h;
            state.st444_sent = false;
            self.changed_tiles_in_frame += 1;
        }

        // Heuristic tuned for UI/text vs 3D/photo:
        // - Sharp luma step edges with compact palette -> UI text / code / dialogue box
        // - OR high sharp chroma transitions (colored text / red-blue badges on dark bg)
        let luma_edge_pct = (sharp_luma_edges * 100).checked_div(samples).unwrap_or(0);
        let chroma_edge_pct = (sharp_chroma_edges * 100).checked_div(samples).unwrap_or(0);

        let is_text_ui = (luma_edge_pct >= 3 && palette_len <= 18)
            || (chroma_edge_pct >= 2 && palette_len <= 22)
            || (luma_edge_pct >= 8 && chroma_edge_pct >= 4);

        state.class = if is_text_ui {
            TileClass::ActiveTextUi
        } else {
            TileClass::NaturalMotion
        };
    }
}

/// Computes one strided FNV-1a signature per scanline (sampling every 16th pixel; <0.12 ms @ 1080p)
/// for fast vertical scroll detection (inspired by AnyDesk DeskRT / Xpra Scroll Encoding).
fn compute_row_signatures(frame: &[u8], width: u32, height: u32, is_rgbx: bool) -> Vec<u64> {
    let stride = (width as usize) * 4;
    let mut sigs = Vec::with_capacity(height as usize);
    for y in 0..height {
        let row = (y as usize) * stride;
        let mut h: u64 = 0xcbf2_9ce4_8422_2325;
        let mut x = 0u32;
        while x < width {
            let off = row + (x as usize) * 4;
            let (r, g, b) = if is_rgbx {
                (frame[off], frame[off + 1], frame[off + 2])
            } else {
                (frame[off + 2], frame[off + 1], frame[off])
            };
            h ^= u64::from(r) | (u64::from(g) << 8) | (u64::from(b) << 16);
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
            x += 16;
        }
        sigs.push(h);
    }
    sigs
}

/// Detects uniform vertical scroll shift `dy` in `[-180, +180]` pixels by matching row signatures
/// across the central 60% of the viewport (avoids false positives on static top/bottom toolbars).
/// Uses a prime scanline stride (`step_by(3)`) to eliminate aliasing against 16/20/24px font line
/// heights, then verifies the winner densely across all central scanlines.
pub fn detect_vertical_scroll(prev: &[u64], cur: &[u64]) -> i16 {
    let h = prev.len().min(cur.len());
    if h < 128 {
        return 0;
    }
    let y_start = h / 5;
    let y_end = (h * 4) / 5;
    let central_rows = y_end - y_start;

    // Fast exit: if >= 92% of ALL central scanlines are identical at dy == 0, viewport did not scroll.
    let mut zero_matches = 0usize;
    for y in y_start..y_end {
        if prev[y] == cur[y] {
            zero_matches += 1;
        }
    }
    if zero_matches * 100 >= central_rows * 92 {
        return 0;
    }

    // Build non-solid probe rows (skipping uniform blank background runs where row == neighbors)
    // so blank line-spacing rows cannot tie or outvote real scrolled text lines.
    let mut probe_ys = Vec::with_capacity(central_rows / 3 + 1);
    for y in (y_start..y_end).step_by(3) {
        let same_above = y > 0 && cur[y] == cur[y - 1];
        let same_below = y + 1 < h && cur[y] == cur[y + 1];
        if !(same_above && same_below) {
            probe_ys.push(y);
        }
    }
    if probe_ys.len() < 12 {
        return 0;
    }

    let max_shift = (h / 4).min(180) as isize;
    let mut best_dy: isize = 0;
    let mut best_matches: usize = 0;
    for dy in -max_shift..=max_shift {
        if dy == 0 {
            continue;
        }
        let mut matches = 0usize;
        for &y in &probe_ys {
            let py = (y as isize) + dy;
            if py >= 0 && (py as usize) < h && prev[py as usize] == cur[y] {
                matches += 1;
            }
        }
        if matches > best_matches {
            best_matches = matches;
            best_dy = dy;
        }
    }

    if best_dy == 0 || best_matches * 100 < probe_ys.len() * 65 {
        return 0;
    }

    // Dense full-scanline verification around best_dy to confirm exact pixel shift
    let mut dense_matches = 0usize;
    let mut dense_tested = 0usize;
    for (y, &cur_hash) in cur.iter().enumerate().take(y_end).skip(y_start) {
        let py = (y as isize) + best_dy;
        if py >= 0 && (py as usize) < h {
            dense_tested += 1;
            if prev[py as usize] == cur_hash {
                dense_matches += 1;
            }
        }
    }

    if dense_tested > 0 && dense_matches * 100 >= dense_tested * 70 {
        best_dy as i16
    } else {
        0
    }
}

/// Merges connected `ActiveTextUi` tiles into up to 32 hardware VA-API ROI rectangles.
fn merge_mask_to_roi_boxes(
    mask: &[bool],
    cols: usize,
    rows: usize,
    width: u32,
    height: u32,
) -> Vec<VaRoiBox> {
    let mut visited = vec![false; mask.len()];
    let mut boxes = Vec::new();

    for ty in 0..rows {
        for tx in 0..cols {
            let start = ty * cols + tx;
            if !mask[start] || visited[start] {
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
                    if nx < cols && ny < rows {
                        let ni = ny * cols + nx;
                        if mask[ni] && !visited[ni] {
                            visited[ni] = true;
                            stack.push((nx, ny));
                        }
                    }
                }
            }

            let left = ((min_x as u32) * TILE_SIZE) as i32;
            let top = ((min_y as u32) * TILE_SIZE) as i32;
            let right = ((((max_x as u32) + 1) * TILE_SIZE).min(width)) as i32;
            let bottom = ((((max_y as u32) + 1) * TILE_SIZE).min(height)) as i32;
            boxes.push(VaRoiBox {
                left,
                top,
                right,
                bottom,
                // -0.35 normalized QP offset => ~ -14 QP on HEVC/H.264 for crystal-clear UI luma
                qoffset_num: -35,
                qoffset_den: 100,
            });
        }
    }

    // Prioritize largest UI/text boxes if more than 32 disconnected regions exist.
    boxes.sort_by_key(|b| {
        let area = i64::from(b.right - b.left) * i64::from(b.bottom - b.top);
        std::cmp::Reverse(area)
    });
    boxes.truncate(MAX_HARDWARE_ROI_BOXES);
    boxes
}

/// Converts an sRGB pixel `(r, g, b)` to BT.709 full-range `(Cb, Cr)` centered at 128.
#[inline]
pub fn rgb_to_bt709_cbcr(r: u8, g: u8, b: u8) -> (u8, u8) {
    let rf = f32::from(r);
    let gf = f32::from(g);
    let bf = f32::from(b);
    let cb = (-0.114_572 * rf - 0.385_428 * gf + 0.500_000 * bf + 128.0)
        .round()
        .clamp(0.0, 255.0) as u8;
    let cr = (0.500_000 * rf - 0.454_153 * gf - 0.045_847 * bf + 128.0)
        .round()
        .clamp(0.0, 255.0) as u8;
    (cb, cr)
}

/// Fuses BT.709 luma `y` with ST-444 `(cb, cr)` back into exact 4:4:4 RGB (matches Metal shader).
#[inline]
pub fn fuse_bt709_y_cbcr_to_rgb(y: f32, cb: u8, cr: u8) -> (u8, u8, u8) {
    let cbf = (f32::from(cb) - 128.0) / 255.0;
    let crf = (f32::from(cr) - 128.0) / 255.0;
    let r = ((y + 1.574_8 * crf) * 255.0).round().clamp(0.0, 255.0) as u8;
    let g = ((y - 0.187_324 * cbf - 0.468_124 * crf) * 255.0)
        .round()
        .clamp(0.0, 255.0) as u8;
    let b = ((y + 1.855_6 * cbf) * 255.0).round().clamp(0.0, 255.0) as u8;
    (r, g, b)
}

/// Encodes a single `rect` of BT.709 `(Cb, Cr)` pairs using QOI-style RLE + 64-entry palette +
/// 3-bit signed delta opcodes (identical wire format decoded by `St444Decoder.swift`).
pub fn encode_st444_tile_cbcr(
    frame: &[u8],
    width: u32,
    is_rgbx: bool,
    rect: TileRect,
    out: &mut Vec<u8>,
) {
    let stride = (width as usize) * 4;
    let mut index = [(0u8, 0u8); 64];
    let mut prev = (128u8, 128u8);
    let mut run: u8 = 0;

    for row in rect.y..(rect.y + rect.h) {
        let row_off = (row as usize) * stride;
        for col in rect.x..(rect.x + rect.w) {
            let off = row_off + (col as usize) * 4;
            let (r, g, b) = if is_rgbx {
                (frame[off], frame[off + 1], frame[off + 2])
            } else {
                (frame[off + 2], frame[off + 1], frame[off])
            };
            let cur = rgb_to_bt709_cbcr(r, g, b);
            if cur == prev {
                run += 1;
                if run == 64 {
                    out.push(run - 1); // 0b00_xxxxxx RUN (1..64)
                    run = 0;
                }
                continue;
            }
            if run > 0 {
                out.push(run - 1);
                run = 0;
            }

            let h = ((usize::from(cur.0) * 3 + usize::from(cur.1) * 5) & 63) as u8;
            if index[usize::from(h)] == cur {
                out.push(0x40 | h); // 0b01_xxxxxx INDEX
            } else {
                index[usize::from(h)] = cur;
                let dcb = i16::from(cur.0) - i16::from(prev.0);
                let dcr = i16::from(cur.1) - i16::from(prev.1);
                if (-4..=3).contains(&dcb) && (-4..=3).contains(&dcr) {
                    let op = 0x80 | (((dcb + 4) as u8) << 3) | ((dcr + 4) as u8);
                    out.push(op); // 0b10_xxx_yyy SMALL_DIFF
                } else {
                    out.push(0xFE); // LITERAL
                    out.push(cur.0);
                    out.push(cur.1);
                }
            }
            prev = cur;
        }
    }
    if run > 0 {
        out.push(run - 1);
    }
}

/// Decodes a single ST-444 QOI-CbCr tile into tightly packed `w * h * 2` `[Cb, Cr, ...]` bytes.
#[allow(dead_code)]
pub fn decode_st444_tile_cbcr(encoded: &[u8], w: u32, h: u32) -> Result<Vec<u8>> {
    let pixel_count = (w as usize).saturating_mul(h as usize);
    let mut out = Vec::with_capacity(pixel_count * 2);
    let mut index = [(0u8, 0u8); 64];
    let mut prev = (128u8, 128u8);
    let mut i = 0usize;

    while i < encoded.len() && out.len() < pixel_count * 2 {
        let op = encoded[i];
        i += 1;
        if op == 0xFE {
            if i + 2 > encoded.len() {
                bail!("truncated ST-444 literal");
            }
            prev = (encoded[i], encoded[i + 1]);
            i += 2;
            let h_idx = (usize::from(prev.0) * 3 + usize::from(prev.1) * 5) & 63;
            index[h_idx] = prev;
            out.push(prev.0);
            out.push(prev.1);
        } else if (op & 0xC0) == 0x00 {
            let count = usize::from(op & 0x3F) + 1;
            for _ in 0..count {
                if out.len() >= pixel_count * 2 {
                    break;
                }
                out.push(prev.0);
                out.push(prev.1);
            }
        } else if (op & 0xC0) == 0x40 {
            prev = index[usize::from(op & 0x3F)];
            out.push(prev.0);
            out.push(prev.1);
        } else if (op & 0xC0) == 0x80 {
            let dcb = i16::from((op >> 3) & 0x07) - 4;
            let dcr = i16::from(op & 0x07) - 4;
            let cb = (i16::from(prev.0) + dcb).clamp(0, 255) as u8;
            let cr = (i16::from(prev.1) + dcr).clamp(0, 255) as u8;
            prev = (cb, cr);
            let h_idx = (usize::from(prev.0) * 3 + usize::from(prev.1) * 5) & 63;
            index[h_idx] = prev;
            out.push(prev.0);
            out.push(prev.1);
        } else {
            bail!("invalid ST-444 opcode 0x{op:02x}");
        }
    }

    if out.len() != pixel_count * 2 {
        bail!(
            "ST-444 tile size mismatch: decoded {} bytes, expected {}",
            out.len(),
            pixel_count * 2
        );
    }
    Ok(out)
}

/// Serializes selected `ActiveTextUi` tiles into a `FRAME_KIND_ST444_CHROMA` packet payload.
/// Header layout (6 bytes): `[u16 tile_count][u8 flags (bit0=reset_mask, bit1=has_scroll)][u8 reserved][i16 scroll_dy]`
/// (backward-compatible: `flags & 0x02 == 0` uses legacy 4-byte header).
pub fn encode_st444_packet(
    frame: &[u8],
    width: u32,
    is_rgbx: bool,
    tiles: &[TileRect],
    reset_mask: bool,
    scroll_dy: i16,
) -> Option<(Bytes, usize)> {
    if tiles.is_empty() && scroll_dy == 0 {
        return None;
    }

    let has_scroll = scroll_dy != 0;
    let mut body = BytesMut::with_capacity(tiles.len() * 512 + 12);
    body.put_u16(0); // placeholder for actual emitted tile_count
    let flags = u8::from(reset_mask) | if has_scroll { 0x02 } else { 0x00 };
    body.put_u8(flags);
    body.put_u8(0);
    if has_scroll {
        body.put_i16(scroll_dy);
    }

    let mut scratch = Vec::with_capacity(2048);
    let mut emitted = 0usize;

    for &rect in tiles {
        scratch.clear();
        encode_st444_tile_cbcr(frame, width, is_rgbx, rect, &mut scratch);
        let needed = 12 + scratch.len();
        if body.len() + needed > MAX_ST444_PAYLOAD_BYTES {
            break;
        }
        body.put_u16(rect.x as u16);
        body.put_u16(rect.y as u16);
        body.put_u16(rect.w as u16);
        body.put_u16(rect.h as u16);
        body.put_u32(scratch.len() as u32);
        body.put_slice(&scratch);
        emitted += 1;
    }

    if emitted == 0 && !has_scroll {
        return None;
    }
    let count_be = (emitted as u16).to_be_bytes();
    body[0] = count_be[0];
    body[1] = count_be[1];
    Some((body.freeze(), emitted))
}

/// Built-in silicon benchmark (`kagami-host --bench-st444`) comparing:
/// 1. Standard YUV 4:2:0 (Sunshine/Moonlight baseline)
/// 2. YUV 4:2:0 + AMD VCN 4.0 32-Region Hardware ROI
/// 3. VA-API 32-Region Hardware ROI + ST-444 Selective 4:4:4 Chroma Fusion
pub fn run_st444_benchmark() -> Result<()> {
    let (w, h) = (1920u32, 1080u32);
    let mut frame = vec![0u8; (w * h * 4) as usize];

    // Synthesize realistic mixed Cloud App scene:
    // - Top 65%: smooth 3D/CG animated sky + terrain gradient (NaturalMotion)
    // - Bottom 35%: dark IDE / visual-novel dialogue panel with crisp red/cyan/yellow 1-2px text strokes
    for y in 0..h {
        for x in 0..w {
            let off = ((y * w + x) * 4) as usize;
            if y < (h * 65) / 100 {
                // Smooth natural gradient
                frame[off] = ((x * 255) / w) as u8;
                frame[off + 1] = ((y * 200) / h) as u8;
                frame[off + 2] = (128 + ((x + y) / 16) % 100) as u8;
                frame[off + 3] = 255;
            } else {
                // Dark UI surface (#1A1D24) with sharp colored 1px-2px syntax text patterns
                let mut r = 26u8;
                let mut g = 29u8;
                let mut b = 36u8;
                let local_y = y - (h * 65) / 100;
                let line = local_y / 22;
                let gy = local_y % 22;
                let gx = x % 14;
                let in_glyph = (4..16).contains(&gy)
                    && (2..11).contains(&gx)
                    && ((gx == 2 || gy == 4 || gy == 10 || (gx + gy) % 5 == 0)
                        && (x / 14 + line) % 4 != 0);
                if in_glyph {
                    match (x / 140 + line) % 3 {
                        0 => {
                            r = 255;
                            g = 92;
                            b = 114;
                        } // Vivid syntax red/pink
                        1 => {
                            r = 86;
                            g = 224;
                            b = 255;
                        } // Vivid cyan
                        _ => {
                            r = 255;
                            g = 214;
                            b = 102;
                        } // Vivid gold
                    }
                }
                frame[off] = r;
                frame[off + 1] = g;
                frame[off + 2] = b;
                frame[off + 3] = 255;
            }
        }
    }

    let t_cls = Instant::now();
    let mut cls = ContentClassifier::new();
    let analysis = cls.analyze(&frame, w, h, true, &[]);
    let cls_ms = t_cls.elapsed().as_secs_f64() * 1000.0;

    let t_st = Instant::now();
    let (st_bytes, st_tiles) = encode_st444_packet(&frame, w, true, &analysis.text_tiles, true, 0)
        .ok_or_else(|| anyhow::anyhow!("ST-444 produced 0 text tiles"))?;
    let st_enc_ms = t_st.elapsed().as_secs_f64() * 1000.0;

    // Measure exact 4:2:0 chroma subsampling PSNR vs ST-444 fused 4:4:4 PSNR on the text region
    let text_y0 = (h * 65) / 100;
    let mut mse_420 = 0.0f64;
    let mut mse_st444 = 0.0f64;
    let mut count = 0u64;

    // Simulate 2x2 chroma subsampling (exact 4:2:0 upper bound without even quantization loss!)
    for y in (text_y0..h - 1).step_by(2) {
        for x in (0..w - 1).step_by(2) {
            let mut sum_cb = 0u32;
            let mut sum_cr = 0u32;
            for dy in 0..2 {
                for dx in 0..2 {
                    let off = (((y + dy) * w + (x + dx)) * 4) as usize;
                    let (cb, cr) = rgb_to_bt709_cbcr(frame[off], frame[off + 1], frame[off + 2]);
                    sum_cb += u32::from(cb);
                    sum_cr += u32::from(cr);
                }
            }
            let avg_cb = (sum_cb / 4) as u8;
            let avg_cr = (sum_cr / 4) as u8;

            for dy in 0..2 {
                for dx in 0..2 {
                    let off = (((y + dy) * w + (x + dx)) * 4) as usize;
                    let (r0, g0, b0) = (frame[off], frame[off + 1], frame[off + 2]);
                    let y_luma =
                        (0.2126 * f32::from(r0) + 0.7152 * f32::from(g0) + 0.0722 * f32::from(b0))
                            / 255.0;

                    let (r420, g420, b420) = fuse_bt709_y_cbcr_to_rgb(y_luma, avg_cb, avg_cr);
                    let (cb_exact, cr_exact) = rgb_to_bt709_cbcr(r0, g0, b0);
                    let (r444, g444, b444) = fuse_bt709_y_cbcr_to_rgb(y_luma, cb_exact, cr_exact);

                    for (a, b) in [(r0, r420), (g0, g420), (b0, b420)] {
                        let d = f64::from(a) - f64::from(b);
                        mse_420 += d * d;
                    }
                    for (a, b) in [(r0, r444), (g0, g444), (b0, b444)] {
                        let d = f64::from(a) - f64::from(b);
                        mse_st444 += d * d;
                    }
                    count += 3;
                }
            }
        }
    }

    let psnr = |mse: f64| -> f64 {
        if mse <= 1e-9 {
            99.9
        } else {
            10.0 * (255.0f64 * 255.0 / mse).log10()
        }
    };
    let psnr_420 = psnr(mse_420 / count as f64);
    let psnr_st444 = psnr(mse_st444 / count as f64);

    println!("=== Kagami ST-444 + VA-API 32-Region Hardware ROI Benchmark (1920x1080) ===");
    println!(
        "Content Classifier : {:.2} ms | text_tiles={} ({:.1}% screen) | merged_roi_boxes={}",
        cls_ms,
        st_tiles,
        analysis.text_area_ratio * 100.0,
        analysis.roi_boxes.len()
    );
    println!(
        "ST-444 Chroma Pack : {:.2} ms | payload={:.1} KiB ({:.1}x vs raw 4:4:4 chroma)",
        st_enc_ms,
        st_bytes.len() as f64 / 1024.0,
        (w * h * 2) as f64 / st_bytes.len().max(1) as f64
    );
    println!(
        "Text-Region PSNR   : YUV 4:2:0 ceiling = {:.2} dB  vs  ST-444 4:4:4 = {:.2} dB (+{:.2} dB)",
        psnr_420,
        psnr_st444,
        psnr_st444 - psnr_420
    );

    // Also benchmark real AMD VCN 4.0 hardware VA-API encode WITH vs WITHOUT 32-region ROI
    if VaRoiEncoder::is_supported() {
        for (label, codec_id) in [("hevc_vaapi", 1), ("av1_vaapi", 3)] {
            if let Ok(mut enc) =
                VaRoiEncoder::new("/dev/dri/renderD128", w, h, 60, codec_id, 16_000)
            {
                let mut total_us_no_roi = 0u128;
                let mut total_bytes_no_roi = 0usize;
                for i in 0..10 {
                    let t0 = Instant::now();
                    if let Ok(Some(pkt)) = enc.encode_cpu(&frame, w * 4, true, &[], i == 0) {
                        total_us_no_roi += t0.elapsed().as_micros();
                        total_bytes_no_roi += pkt.data.len();
                    }
                }
                let mut total_us_roi = 0u128;
                let mut total_bytes_roi = 0usize;
                for i in 0..10 {
                    let t0 = Instant::now();
                    if let Ok(Some(pkt)) =
                        enc.encode_cpu(&frame, w * 4, true, &analysis.roi_boxes, i == 0)
                    {
                        total_us_roi += t0.elapsed().as_micros();
                        total_bytes_roi += pkt.data.len();
                    }
                }
                println!(
                    "Silicon {:<10} : no-ROI {:.2} ms/frame ({:.1} KiB/f) | 32-ROI {:.2} ms/frame ({:.1} KiB/f)",
                    label,
                    total_us_no_roi as f64 / 10_000.0,
                    total_bytes_no_roi as f64 / 10_240.0,
                    total_us_roi as f64 / 10_000.0,
                    total_bytes_roi as f64 / 10_240.0
                );
            }
        }
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn st444_tile_codec_roundtrips_colored_text_losslessly() {
        let (w, h) = (128u32, 128u32);
        let mut frame = vec![0u8; (w * h * 4) as usize];
        for y in 0..h {
            for x in 0..w {
                let off = ((y * w + x) * 4) as usize;
                let is_stroke = (x % 7 == 0) || (y % 9 == 0);
                frame[off] = if is_stroke { 255 } else { 20 };
                frame[off + 1] = if is_stroke { 80 } else { 24 };
                frame[off + 2] = if is_stroke { 120 } else { 32 };
                frame[off + 3] = 255;
            }
        }
        let rect = TileRect {
            x: 0,
            y: 0,
            w: 64,
            h: 64,
        };
        let mut enc = Vec::new();
        encode_st444_tile_cbcr(&frame, w, true, rect, &mut enc);
        // Should compress 8192 bytes of CbCr by >4x even on a dense 7x9 grid
        assert!(enc.len() < 2048, "unexpectedly large tile: {}", enc.len());

        let dec = decode_st444_tile_cbcr(&enc, 64, 64).unwrap();
        assert_eq!(dec.len(), 64 * 64 * 2);
        for y in 0..64u32 {
            for x in 0..64u32 {
                let off = ((y * w + x) * 4) as usize;
                let (exp_cb, exp_cr) =
                    rgb_to_bt709_cbcr(frame[off], frame[off + 1], frame[off + 2]);
                let di = ((y * 64 + x) * 2) as usize;
                assert_eq!((dec[di], dec[di + 1]), (exp_cb, exp_cr));
            }
        }
    }

    #[test]
    fn classifier_separates_smooth_sky_from_colored_text_panel() {
        let (w, h) = (256u32, 256u32);
        let mut frame = vec![0u8; (w * h * 4) as usize];
        for y in 0..h {
            for x in 0..w {
                let off = ((y * w + x) * 4) as usize;
                if y < 128 {
                    // Smooth gradient -> NaturalMotion
                    frame[off] = (x / 2) as u8;
                    frame[off + 1] = (y / 2) as u8;
                    frame[off + 2] = 180;
                } else {
                    // Sharp colored UI text -> ActiveTextUi
                    let glyph = (x % 6 < 2) && (y % 8 < 5);
                    frame[off] = if glyph { 250 } else { 20 };
                    frame[off + 1] = if glyph { 70 } else { 22 };
                    frame[off + 2] = if glyph { 90 } else { 28 };
                }
                frame[off + 3] = 255;
            }
        }
        let mut cls = ContentClassifier::new();
        let res = cls.analyze(&frame, w, h, true, &[]);
        assert!(!res.text_tiles.is_empty());
        assert!(!res.roi_boxes.is_empty());
        // Bottom half (y >= 128) must be detected as ROI; top half must NOT be.
        assert!(res.roi_boxes.iter().all(|r| r.top >= 128));
    }

    #[test]
    fn scroll_detector_cuts_ide_scrolling_st444_tiles_by_over_5x() {
        let (w, h) = (512u32, 512u32); // 8x8 = 64 tiles
        let make_code_frame = |scroll: u32| -> Vec<u8> {
            let mut f = vec![24u8; (w * h * 4) as usize];
            for y in 0..h {
                let sy = y + scroll;
                let line = sy / 20;
                let gy = sy % 20;
                for x in 0..w {
                    let gx = x % 11;
                    let off = ((y * w + x) * 4) as usize;
                    #[allow(clippy::manual_is_multiple_of)]
                    let glyph = (3..=14).contains(&gy)
                        && (1..=8).contains(&gx)
                        && (gx == 1 || gy == 3 || gy == 9)
                        && ((x / 11 + line * 7 + (line * line) % 5) % 3 != 0);
                    if glyph {
                        f[off] = 255;
                        f[off + 1] = 92;
                        f[off + 2] = 114;
                    }
                    f[off + 3] = 255;
                }
            }
            f
        };

        let f0 = make_code_frame(0);
        let f1 = make_code_frame(24); // Scrolled up by 24 pixels!

        let mut cls = ContentClassifier::new();
        let a0 = cls.analyze(&f0, w, h, true, &[]);
        assert!(a0.text_tiles.len() >= 48);

        // Identical frame must trigger zero-bandwidth static detection!
        let a_static = cls.analyze(&f0, w, h, true, &[]);
        assert!(a_static.is_frame_static);
        assert!(a_static.text_tiles.is_empty());

        // Scrolled frame must detect scroll_dy == 24 and emit ONLY the tight 24px-tall bottom strip!
        let a1 = cls.analyze(&f1, w, h, true, &[]);
        assert_eq!(a1.scroll_dy, 24);
        assert!(!a1.is_frame_static);
        let strip_px: u32 = a1.text_tiles.iter().map(|t| t.w * t.h).sum();
        assert!(
            a1.text_tiles.len() <= 8 && strip_px <= w * 24,
            "expected tight 24px edge strip (<=8 tiles, <={} px), got {} tiles / {} px",
            w * 24,
            a1.text_tiles.len(),
            strip_px
        );
    }
}
