// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Built-in animated Visual Novel & Strategy Grid diagnostic frame generator.

use std::sync::{Arc, Mutex};
use std::time::Instant;

/// Shared interactive cursor state updated by incoming client pointer events
/// when running with `--source test`.
#[derive(Debug, Default)]
pub struct InteractiveTestState {
    pub cursor_x: f32,
    pub cursor_y: f32,
    pub clicked_count: u32,
    pub last_key: u16,
    pub last_interaction: Option<Instant>,
}

/// Pure-Rust animated Visual Novel + Strategy Grid test frame generator (BGRA).
///
/// Cycles between 3.0s smooth 60fps animation and 2.5s stillness so users can
/// observe both hardware video latency and Progressive Lossless Text Sharpening
/// (`LOSSLESS_PNG`) without needing an active desktop session.
pub struct TestPatternGenerator {
    width: usize,
    height: usize,
    start: Instant,
    frame_idx: u64,
    interactive: Arc<Mutex<InteractiveTestState>>,
    last_static_frame: Vec<u8>,
    static_valid: bool,
}

impl TestPatternGenerator {
    pub fn new(width: u32, height: u32, interactive: Arc<Mutex<InteractiveTestState>>) -> Self {
        Self {
            width: width as usize,
            height: height as usize,
            start: Instant::now(),
            frame_idx: 0,
            interactive,
            last_static_frame: Vec::new(),
            static_valid: false,
        }
    }

    pub fn next_frame(&mut self) -> Vec<u8> {
        self.frame_idx += 1;
        let elapsed = self.start.elapsed().as_secs_f32();
        let cycle = elapsed % 5.5;

        let (cx, cy, clicks, last_key, recently_interacted) = {
            let st = self.interactive.lock().unwrap();
            let recent = st
                .last_interaction
                .map(|t| t.elapsed().as_secs_f32() < 0.8)
                .unwrap_or(false);
            (
                st.cursor_x,
                st.cursor_y,
                st.clicked_count,
                st.last_key,
                recent,
            )
        };

        // Hold completely pixel-identical frames during the 2.5s stillness window
        // (unless the user moves/clicks the mouse) to trigger Progressive Lossless Refinement!
        let in_still_window = cycle >= 3.0 && !recently_interacted;
        if in_still_window && self.static_valid {
            return self.last_static_frame.clone();
        }

        let w = self.width;
        let h = self.height;
        let mut buf = vec![0u8; w * h * 4];

        // 1. Anime twilight gradient sky background
        for y in 0..h {
            let t = y as f32 / h as f32;
            let r = (24.0 + 48.0 * t * t) as u8;
            let g = (22.0 + 26.0 * t) as u8;
            let b = (46.0 + 58.0 * (1.0 - (t - 0.5).abs())) as u8;
            let row = &mut buf[y * w * 4..(y + 1) * w * 4];
            for px in row.as_chunks_mut::<4>().0 {
                px[0] = b;
                px[1] = g;
                px[2] = r;
                px[3] = 255;
            }
        }

        // 2. Strategy-game crisp 1px tactical grid (top-left quadrant, exposes 4:2:0 chroma blur)
        let gx0 = 48;
        let gy0 = 48;
        let gw = 540;
        let gh = 340;
        fill_rect(&mut buf, w, h, gx0, gy0, gw, gh, [30, 24, 22, 255]);
        for x in (gx0..=gx0 + gw).step_by(36) {
            draw_vline(&mut buf, w, h, x, gy0, gy0 + gh, [82, 58, 48, 255]);
        }
        for y in (gy0..=gy0 + gh).step_by(34) {
            draw_hline(&mut buf, w, h, gx0, gx0 + gw, y, [82, 58, 48, 255]);
        }
        draw_rect_outline(&mut buf, w, h, gx0, gy0, gw, gh, [245, 195, 130, 255]);
        draw_text(
            &mut buf,
            w,
            h,
            gx0 + 16,
            gy0 + 14,
            2,
            "STRATEGY MAP // 1PX CHROMA TEST",
            [255, 220, 140, 255],
        );
        draw_text(
            &mut buf,
            w,
            h,
            gx0 + 16,
            gy0 + 44,
            1,
            "RED TEXT ON DARK: 1920X1080  POP +42.8%  GOLD 9,420",
            [70, 75, 255, 255],
        );
        draw_text(
            &mut buf,
            w,
            h,
            gx0 + 16,
            gy0 + 62,
            1,
            "CYAN TEXT ON DARK: TURN 128  STABILITY +3  TECH LV.9",
            [255, 240, 80, 255],
        );
        draw_text(
            &mut buf,
            w,
            h,
            gx0 + 16,
            gy0 + 80,
            1,
            "MAGENTA SMALL FONT: WATCH 4:2:0 SNAP TO LOSSLESS PNG",
            [240, 110, 255, 255],
        );

        // Animated sweep bar (stops during still window)
        let phase = if in_still_window {
            0.5
        } else {
            (elapsed * 1.4).sin() * 0.5 + 0.5
        };
        let bar_x = gx0 + 20 + ((gw - 80) as f32 * phase) as usize;
        fill_rect(
            &mut buf,
            w,
            h,
            bar_x,
            gy0 + 120,
            48,
            160,
            [247, 166, 203, 255],
        );
        fill_rect(
            &mut buf,
            w,
            h,
            bar_x + 12,
            gy0 + 140,
            24,
            120,
            [255, 225, 137, 255],
        );

        // 3. Status panel (top-right)
        let sx0 = 630;
        let sy0 = 48;
        let sw = 600;
        let sh = 340;
        fill_rect(&mut buf, w, h, sx0, sy0, sw, sh, [38, 28, 34, 255]);
        draw_rect_outline(&mut buf, w, h, sx0, sy0, sw, sh, [235, 150, 210, 255]);
        draw_text(
            &mut buf,
            w,
            h,
            sx0 + 20,
            sy0 + 18,
            2,
            "KAGAMI (MIRROR) // MVP",
            [250, 215, 245, 255],
        );
        let mode_label = if in_still_window {
            "PHASE: STILL (TRIGGERING LOSSLESS PNG)"
        } else {
            "PHASE: MOTION (60FPS VA-API STREAM)"
        };
        let mode_color = if in_still_window {
            [140, 255, 165, 255]
        } else {
            [120, 210, 255, 255]
        };
        draw_text(
            &mut buf,
            w,
            h,
            sx0 + 20,
            sy0 + 58,
            2,
            mode_label,
            mode_color,
        );
        let stats = format!(
            "FRAME: {:06}  CLICKS: {}  KEY: {}",
            if in_still_window { 0 } else { self.frame_idx },
            clicks,
            last_key
        );
        draw_text(
            &mut buf,
            w,
            h,
            sx0 + 20,
            sy0 + 100,
            2,
            &stats,
            [230, 230, 240, 255],
        );
        draw_text(
            &mut buf,
            w,
            h,
            sx0 + 20,
            sy0 + 144,
            1,
            "MOVE MOUSE OVER WINDOW TO TEST ABSOLUTE POINTER.",
            [200, 210, 230, 255],
        );
        draw_text(
            &mut buf,
            w,
            h,
            sx0 + 20,
            sy0 + 166,
            1,
            "PRESS CMD+H TO TOGGLE TELEMETRY HUD.",
            [200, 210, 230, 255],
        );
        draw_text(
            &mut buf,
            w,
            h,
            sx0 + 20,
            sy0 + 188,
            1,
            "PRESS CMD+L TO TOGGLE LOSSLESS SHARPENING LIVE.",
            [200, 210, 230, 255],
        );

        // 4. Visual Novel dialogue box at bottom
        let bx0 = 48;
        let by0 = 430;
        let bw = w - 96;
        let bh = 240;
        fill_rect(&mut buf, w, h, bx0, by0, bw, bh, [34, 24, 28, 255]);
        draw_rect_outline(&mut buf, w, h, bx0, by0, bw, bh, [247, 166, 203, 255]);
        draw_rect_outline(
            &mut buf,
            w,
            h,
            bx0 + 3,
            by0 + 3,
            bw - 6,
            bh - 6,
            [150, 100, 140, 255],
        );

        // Speaker plate
        fill_rect(
            &mut buf,
            w,
            h,
            bx0 + 24,
            by0 - 20,
            230,
            36,
            [180, 95, 145, 255],
        );
        draw_text(
            &mut buf,
            w,
            h,
            bx0 + 40,
            by0 - 10,
            2,
            "HOTARU // VN",
            [255, 255, 255, 255],
        );

        draw_text(
            &mut buf,
            w,
            h,
            bx0 + 32,
            by0 + 42,
            2,
            "\"EVEN THE FAINTEST SERIF STAYS RAZOR-SHARP OVER WI-FI.\"",
            [248, 246, 255, 255],
        );
        draw_text(
            &mut buf,
            w,
            h,
            bx0 + 32,
            by0 + 88,
            2,
            "VOCABULARY: EPHEMERAL / SERENDIPITY / MELANCHOLY / LUSTROUS",
            [140, 235, 255, 255],
        );
        draw_text(
            &mut buf,
            w,
            h,
            bx0 + 32,
            by0 + 136,
            1,
            "FINE PRINT CHECK: THE QUICK BROWN FOX JUMPS OVER THE LAZY DOG 0123456789 !@#$%^&*()",
            [100, 120, 255, 255],
        );
        draw_text(
            &mut buf,
            w,
            h,
            bx0 + 32,
            by0 + 162,
            1,
            "SMALL GREEN CHECK: SINGLE-WINDOW QUIC STREAM + PROGRESSIVE LOSSLESS REFINEMENT",
            [120, 255, 155, 255],
        );

        // 5. Interactive pointer crosshair (tracks Mac cursor live!)
        if cx > 0.0 || cy > 0.0 {
            let px = ((cx.clamp(0.0, 1.0)) * (w.saturating_sub(1)) as f32) as usize;
            let py = ((cy.clamp(0.0, 1.0)) * (h.saturating_sub(1)) as f32) as usize;
            let x1 = px.saturating_sub(18);
            let x2 = (px + 18).min(w - 1);
            let y1 = py.saturating_sub(18);
            let y2 = (py + 18).min(h - 1);
            draw_hline(&mut buf, w, h, x1, x2, py, [100, 255, 255, 255]);
            draw_vline(&mut buf, w, h, px, y1, y2, [100, 255, 255, 255]);
            fill_rect(
                &mut buf,
                w,
                h,
                px.saturating_sub(3),
                py.saturating_sub(3),
                7,
                7,
                [120, 110, 255, 255],
            );
        }

        if in_still_window {
            self.last_static_frame = buf.clone();
            self.static_valid = true;
        } else {
            self.static_valid = false;
        }

        buf
    }
}

fn put_px(buf: &mut [u8], w: usize, h: usize, x: usize, y: usize, bgra: [u8; 4]) {
    if x < w && y < h {
        let i = (y * w + x) * 4;
        buf[i..i + 4].copy_from_slice(&bgra);
    }
}

fn fill_rect(
    buf: &mut [u8],
    w: usize,
    h: usize,
    x0: usize,
    y0: usize,
    rw: usize,
    rh: usize,
    bgra: [u8; 4],
) {
    for y in y0..(y0 + rh).min(h) {
        let row_start = y * w * 4;
        for x in x0..(x0 + rw).min(w) {
            let i = row_start + x * 4;
            buf[i..i + 4].copy_from_slice(&bgra);
        }
    }
}

fn draw_hline(buf: &mut [u8], w: usize, h: usize, x0: usize, x1: usize, y: usize, bgra: [u8; 4]) {
    if y >= h {
        return;
    }
    for x in x0..=x1.min(w - 1) {
        put_px(buf, w, h, x, y, bgra);
    }
}

fn draw_vline(buf: &mut [u8], w: usize, h: usize, x: usize, y0: usize, y1: usize, bgra: [u8; 4]) {
    if x >= w {
        return;
    }
    for y in y0..=y1.min(h - 1) {
        put_px(buf, w, h, x, y, bgra);
    }
}

fn draw_rect_outline(
    buf: &mut [u8],
    w: usize,
    h: usize,
    x0: usize,
    y0: usize,
    rw: usize,
    rh: usize,
    bgra: [u8; 4],
) {
    draw_hline(buf, w, h, x0, x0 + rw, y0, bgra);
    draw_hline(buf, w, h, x0, x0 + rw, y0 + rh, bgra);
    draw_vline(buf, w, h, x0, y0, y0 + rh, bgra);
    draw_vline(buf, w, h, x0 + rw, y0, y0 + rh, bgra);
}

/// Minimal embedded 5x7 uppercase ASCII font for crisp diagnostic text rendering.
fn draw_text(
    buf: &mut [u8],
    w: usize,
    h: usize,
    x0: usize,
    y0: usize,
    scale: usize,
    text: &str,
    bgra: [u8; 4],
) {
    let mut cx = x0;
    for ch in text.chars() {
        let glyph = glyph_5x7(ch.to_ascii_uppercase());
        for (row_idx, row_bits) in glyph.iter().enumerate() {
            for col_idx in 0..5 {
                if (row_bits >> (4 - col_idx)) & 1 != 0 {
                    fill_rect(
                        buf,
                        w,
                        h,
                        cx + col_idx * scale,
                        y0 + row_idx * scale,
                        scale,
                        scale,
                        bgra,
                    );
                }
            }
        }
        cx += 6 * scale;
    }
}

fn glyph_5x7(c: char) -> [u8; 7] {
    match c {
        'A' => [
            0b01110, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001,
        ],
        'B' => [
            0b11110, 0b10001, 0b10001, 0b11110, 0b10001, 0b10001, 0b11110,
        ],
        'C' => [
            0b01110, 0b10001, 0b10000, 0b10000, 0b10000, 0b10001, 0b01110,
        ],
        'D' => [
            0b11100, 0b10010, 0b10001, 0b10001, 0b10001, 0b10010, 0b11100,
        ],
        'E' => [
            0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b11111,
        ],
        'F' => [
            0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b10000,
        ],
        'G' => [
            0b01110, 0b10001, 0b10000, 0b10111, 0b10001, 0b10001, 0b01111,
        ],
        'H' => [
            0b10001, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001,
        ],
        'I' => [
            0b01110, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110,
        ],
        'J' => [
            0b00111, 0b00010, 0b00010, 0b00010, 0b10010, 0b10010, 0b01100,
        ],
        'K' => [
            0b10001, 0b10010, 0b10100, 0b11000, 0b10100, 0b10010, 0b10001,
        ],
        'L' => [
            0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b11111,
        ],
        'M' => [
            0b10001, 0b11011, 0b10101, 0b10101, 0b10001, 0b10001, 0b10001,
        ],
        'N' => [
            0b10001, 0b11001, 0b10101, 0b10011, 0b10001, 0b10001, 0b10001,
        ],
        'O' => [
            0b01110, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110,
        ],
        'P' => [
            0b11110, 0b10001, 0b10001, 0b11110, 0b10000, 0b10000, 0b10000,
        ],
        'Q' => [
            0b01110, 0b10001, 0b10001, 0b10001, 0b10101, 0b10010, 0b01101,
        ],
        'R' => [
            0b11110, 0b10001, 0b10001, 0b11110, 0b10100, 0b10010, 0b10001,
        ],
        'S' => [
            0b01111, 0b10000, 0b10000, 0b01110, 0b00001, 0b00001, 0b11110,
        ],
        'T' => [
            0b11111, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100,
        ],
        'U' => [
            0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110,
        ],
        'V' => [
            0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01010, 0b00100,
        ],
        'W' => [
            0b10001, 0b10001, 0b10001, 0b10101, 0b10101, 0b11011, 0b10001,
        ],
        'X' => [
            0b10001, 0b10001, 0b01010, 0b00100, 0b01010, 0b10001, 0b10001,
        ],
        'Y' => [
            0b10001, 0b10001, 0b01010, 0b00100, 0b00100, 0b00100, 0b00100,
        ],
        'Z' => [
            0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b10000, 0b11111,
        ],
        '0' => [
            0b01110, 0b10001, 0b10011, 0b10101, 0b11001, 0b10001, 0b01110,
        ],
        '1' => [
            0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110,
        ],
        '2' => [
            0b01110, 0b10001, 0b00001, 0b00110, 0b01000, 0b10000, 0b11111,
        ],
        '3' => [
            0b11110, 0b00001, 0b00001, 0b01110, 0b00001, 0b00001, 0b11110,
        ],
        '4' => [
            0b00010, 0b00110, 0b01010, 0b10010, 0b11111, 0b00010, 0b00010,
        ],
        '5' => [
            0b11111, 0b10000, 0b11110, 0b00001, 0b00001, 0b10001, 0b01110,
        ],
        '6' => [
            0b01110, 0b10000, 0b11110, 0b10001, 0b10001, 0b10001, 0b01110,
        ],
        '7' => [
            0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000,
        ],
        '8' => [
            0b01110, 0b10001, 0b10001, 0b01110, 0b10001, 0b10001, 0b01110,
        ],
        '9' => [
            0b01110, 0b10001, 0b10001, 0b01111, 0b00001, 0b00001, 0b01110,
        ],
        ':' => [
            0b00000, 0b00100, 0b00100, 0b00000, 0b00100, 0b00100, 0b00000,
        ],
        '.' => [
            0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b00100, 0b00100,
        ],
        ',' => [
            0b00000, 0b00000, 0b00000, 0b00000, 0b00100, 0b00100, 0b01000,
        ],
        '-' => [
            0b00000, 0b00000, 0b00000, 0b11111, 0b00000, 0b00000, 0b00000,
        ],
        '+' => [
            0b00000, 0b00100, 0b00100, 0b11111, 0b00100, 0b00100, 0b00000,
        ],
        '/' => [
            0b00001, 0b00010, 0b00010, 0b00100, 0b01000, 0b01000, 0b10000,
        ],
        '(' => [
            0b00010, 0b00100, 0b01000, 0b01000, 0b01000, 0b00100, 0b00010,
        ],
        ')' => [
            0b01000, 0b00100, 0b00010, 0b00010, 0b00010, 0b00100, 0b01000,
        ],
        '"' => [
            0b01010, 0b01010, 0b00000, 0b00000, 0b00000, 0b00000, 0b00000,
        ],
        '!' => [
            0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00000, 0b00100,
        ],
        '%' => [
            0b11001, 0b11010, 0b00010, 0b00100, 0b01000, 0b01011, 0b10011,
        ],
        _ => [0b00000; 7],
    }
}
