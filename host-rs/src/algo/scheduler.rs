// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! **Cross-Layer Frame-Semantic QUIC Scheduler + Gilbert-Elliott Burst-Loss Adaptive RS-FEC**.
//!
//! Traditional remote desktop protocols (RDP/TCP) suffer severe Head-of-Line (HoL) tail latency
//! under Wi-Fi interference, while static-FEC UDP streamers waste bandwidth on clean links and
//! fail under correlated burst losses.
//!
//! This module implements:
//! 1. [`GilbertElliottEstimator`]: Online 2-state Markov channel estimator tracking burst onset
//!    probability $p = P(G \to B)$, recovery probability $r = P(B \to G)$, and mean burst length
//!    $L_b = 1 / r$.
//! 2. [`JointRateFecAllocator`]: Given `mini-GCC` total link budget $B_{\text{gcc}}$, solves
//!    for the minimum Reed-Solomon parity overhead $m^*$ meeting a target burst-loss residual
//!    probability, splitting $B_{\text{gcc}} = R_v + R_f$ cleanly between video and FEC.
//! 3. [`CrossLayerScheduler`]: Routes frames by semantic tier (Control/ST-444 reliable Priority 100,
//!    IDR/T0 high-FEC, T1 normal-FEC, T2 deadline-bounded disposable) and automatically engages
//!    RFC 9221 QUIC Datagrams when Wi-Fi loss emerges.
//! 4. [`run_transport_benchmark`]: Reproducible 4-way ablation benchmark (`--bench-transport`)
//!    comparing Reliable-TCP (RDP), Unprotected-UDP+PLI, Fixed-15%-FEC, and Kagami Cross-Layer
//!    under Gilbert-Elliott bursty Wi-Fi channels.

use anyhow::Result;

use crate::algo::fec::{decode_frame_fec, encode_frame_fec, DEFAULT_MAX_SHARD_BYTES};

/// Semantic priority tier for cross-layer QUIC scheduling.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FrameSemanticTier {
    /// Control, input, cursor shape, and ST-444 chroma patches (Priority 100 reliable).
    ControlAndSideband,
    /// IDR keyframes and base temporal layer T0 (critical reference chain).
    KeyOrBaseLayer,
    /// Reference inter-frame (temporal layer T1).
    ReferenceInter,
    /// Non-reference disposable inter-frame (temporal layer T2; droppable past deadline).
    DisposableInter,
}

/// Transport route decision produced by [`CrossLayerScheduler`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ScheduleDecision {
    pub use_datagram_fec: bool,
    pub fec_overhead_pct: u8,
    pub video_bitrate_kbps: u32,
    pub fec_bitrate_kbps: u32,
    pub drop_if_stale_ms: u32,
}

/// Online Gilbert-Elliott 2-state Markov burst-loss channel estimator.
#[derive(Debug, Clone)]
pub struct GilbertElliottEstimator {
    /// Estimated steady-state loss probability in `[0.0, 1.0]`.
    pub loss_rate: f64,
    /// Estimated mean consecutive drop burst length `L_b >= 1.0`.
    pub mean_burst_len: f64,
    /// Estimated transition `G -> B` probability `p`.
    pub p_gb: f64,
    /// Estimated transition `B -> G` probability `r = 1 / L_b`.
    pub p_bg: f64,
    /// Consecutive clean feedback windows (used for hysteresis when leaving Datagram FEC mode).
    clean_windows: u32,
}

impl Default for GilbertElliottEstimator {
    fn default() -> Self {
        Self::new()
    }
}

impl GilbertElliottEstimator {
    pub fn new() -> Self {
        Self {
            loss_rate: 0.0,
            mean_burst_len: 1.0,
            p_gb: 0.0,
            p_bg: 1.0,
            clean_windows: 0,
        }
    }

    /// Updates channel statistics from a periodic client feedback sample.
    pub fn update(&mut self, packet_loss_pct: f64, observed_burst_len: f64) {
        let loss = (packet_loss_pct / 100.0).clamp(0.0, 0.50);
        let burst = observed_burst_len.clamp(1.0, 12.0);

        // Fast rise on sudden interference, smooth decay when recovering.
        let alpha_loss = if loss > self.loss_rate { 0.55 } else { 0.20 };
        self.loss_rate = alpha_loss * loss + (1.0 - alpha_loss) * self.loss_rate;

        if loss > 0.002 {
            let alpha_burst = if burst > self.mean_burst_len {
                0.50
            } else {
                0.25
            };
            self.mean_burst_len =
                (alpha_burst * burst + (1.0 - alpha_burst) * self.mean_burst_len).clamp(1.0, 12.0);
            self.clean_windows = 0;
        } else {
            self.clean_windows = self.clean_windows.saturating_add(1);
            if self.clean_windows >= 10 {
                self.mean_burst_len = (self.mean_burst_len * 0.8 + 1.0 * 0.2).max(1.0);
            }
        }

        // Solve 2-state Markov stationary equations: pi_B = p / (p + r), r = 1 / L_b.
        self.p_bg = (1.0 / self.mean_burst_len).clamp(0.08, 1.0);
        let pi_b = self.loss_rate.clamp(0.0, 0.45);
        self.p_gb = if pi_b >= 0.45 {
            self.p_bg * 0.82
        } else {
            (pi_b * self.p_bg) / (1.0 - pi_b).max(1e-6)
        };
    }

    /// Computes burst-aware RS-FEC parity overhead (%) for a frame with `k` data shards
    /// and target residual failure tolerance (`strict = true` for IDR/T0).
    pub fn recommend_fec_pct(&self, k: usize, strict: bool) -> u8 {
        if self.loss_rate < 0.003 {
            return 0;
        }
        let k_f = (k.max(4)) as f64;
        // Under a Gilbert-Elliott burst channel, variance of lost shards scales with
        // (2 * L_b - 1) compared to an i.i.d. binomial channel!
        let mean_lost = k_f * self.loss_rate;
        let burst_factor = (2.0 * self.mean_burst_len - 1.0).max(1.0);
        let std_lost = (k_f * self.loss_rate * (1.0 - self.loss_rate) * burst_factor).sqrt();
        // z = 2.6 (~99.5% frame recovery) for P-frames; z = 3.2 (~99.93%) for IDR/T0.
        let z = if strict { 3.2 } else { 2.6 };
        let needed_parity = (mean_lost + z * std_lost + 0.5 * self.mean_burst_len).ceil();
        let pct = ((needed_parity / k_f) * 100.0).ceil() as u32;
        pct.clamp(8, 45) as u8
    }

    /// Returns `true` when automatic RFC 9221 Datagram + RS-FEC mode should stay active.
    pub fn should_use_datagrams(&self) -> bool {
        self.loss_rate >= 0.004 || self.clean_windows < 15 && self.loss_rate >= 0.0015
    }
}

/// Stateful cross-layer QUIC scheduler solving joint `(R_v, R_f)` budget allocation.
pub struct CrossLayerScheduler {
    pub channel: GilbertElliottEstimator,
    pub auto_datagram_mode: bool,
    pub datagram_active: bool,
}

impl Default for CrossLayerScheduler {
    fn default() -> Self {
        Self::new(true)
    }
}

impl CrossLayerScheduler {
    pub fn new(auto_datagram_mode: bool) -> Self {
        Self {
            channel: GilbertElliottEstimator::new(),
            auto_datagram_mode,
            datagram_active: false,
        }
    }

    /// Ingests periodic feedback and computes joint video/FEC allocation from `total_budget_kbps`.
    pub fn on_feedback(
        &mut self,
        total_budget_kbps: u32,
        packet_loss_pct: f64,
        observed_burst_len: f64,
        rtt_ms: f64,
    ) -> ScheduleDecision {
        self.channel.update(packet_loss_pct, observed_burst_len);
        if self.auto_datagram_mode {
            self.datagram_active = self.channel.should_use_datagrams();
        }
        self.decide(
            total_budget_kbps,
            FrameSemanticTier::ReferenceInter,
            24,
            rtt_ms,
        )
    }

    /// Computes exact per-frame transport route and joint rate split `R_v + R_f <= B_gcc`.
    pub fn decide(
        &self,
        total_budget_kbps: u32,
        tier: FrameSemanticTier,
        estimated_shards_k: usize,
        rtt_ms: f64,
    ) -> ScheduleDecision {
        if tier == FrameSemanticTier::ControlAndSideband {
            return ScheduleDecision {
                use_datagram_fec: false,
                fec_overhead_pct: 0,
                video_bitrate_kbps: total_budget_kbps,
                fec_bitrate_kbps: 0,
                drop_if_stale_ms: 0,
            };
        }

        let strict = tier == FrameSemanticTier::KeyOrBaseLayer;
        let fec_pct = if self.datagram_active {
            let base = self.channel.recommend_fec_pct(estimated_shards_k, strict);
            if tier == FrameSemanticTier::DisposableInter {
                (base * 2 / 3).min(base)
            } else {
                base
            }
        } else {
            0
        };

        // Joint Rate-FEC split: R_v = B_gcc / (1 + fec_pct/100), R_f = B_gcc - R_v.
        let video_kbps = ((u64::from(total_budget_kbps) * 100) / (100 + u64::from(fec_pct))) as u32;
        let video_kbps = video_kbps.max(1_500);
        let fec_kbps = total_budget_kbps.saturating_sub(video_kbps);

        let deadline_ms = match tier {
            FrameSemanticTier::KeyOrBaseLayer => ((rtt_ms * 2.5).max(40.0)) as u32,
            FrameSemanticTier::ReferenceInter => ((rtt_ms * 1.8).max(28.0)) as u32,
            FrameSemanticTier::DisposableInter => ((rtt_ms * 1.2).max(16.0)) as u32,
            FrameSemanticTier::ControlAndSideband => 0,
        };

        ScheduleDecision {
            use_datagram_fec: self.datagram_active,
            fec_overhead_pct: fec_pct,
            video_bitrate_kbps: video_kbps,
            fec_bitrate_kbps: fec_kbps,
            drop_if_stale_ms: deadline_ms,
        }
    }
}

/// Deterministic Gilbert-Elliott 2-state Markov channel simulator for reproducible ablations.
struct GilbertElliottChannel {
    in_bad: bool,
    p_gb: f64,
    p_bg: f64,
    rng: u64,
}

impl GilbertElliottChannel {
    fn new(loss_rate: f64, mean_burst_len: f64, seed: u64) -> Self {
        let p_bg = (1.0 / mean_burst_len.max(1.0)).clamp(0.05, 1.0);
        let p_gb = if loss_rate <= 0.0 {
            0.0
        } else {
            (loss_rate * p_bg / (1.0 - loss_rate).max(1e-6)).clamp(0.0, 1.0)
        };
        Self {
            in_bad: false,
            p_gb,
            p_bg,
            rng: seed ^ 0x9e37_79b9_7f4a_7c15,
        }
    }

    fn next_f64(&mut self) -> f64 {
        self.rng ^= self.rng >> 12;
        self.rng ^= self.rng << 25;
        self.rng ^= self.rng >> 27;
        let bits = self.rng.wrapping_mul(0x2545_f491_4f6c_1dd1) >> 11;
        (bits as f64) / ((1u64 << 53) as f64)
    }

    /// Returns `true` if the next packet/shard is dropped by the channel.
    fn step_is_dropped(&mut self) -> bool {
        let u = self.next_f64();
        if self.in_bad {
            if u < self.p_bg {
                self.in_bad = false;
            }
        } else if u < self.p_gb {
            self.in_bad = true;
        }
        self.in_bad
    }
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = (((sorted.len() - 1) as f64) * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

/// Reproducible 4-way transport ablation benchmark (`kagami-host --bench-transport`)
/// evaluating P50/P95/P99 frame latency, stall ratio, and goodput across Gilbert-Elliott channels.
pub fn run_transport_benchmark() -> Result<()> {
    let frames = 600usize;
    let frame_bytes: usize = 36 * 1024; // ~17.3 Mbps @ 60fps typical high-res HEVC/AV1 frame
    let base_one_way_ms = 3.0f64;
    let rtt_ms = 6.0f64;
    let frame_interval_ms = 1000.0 / 60.0;
    let payload: Vec<u8> = (0..frame_bytes)
        .map(|i| ((i * 97 + 13) & 0xff) as u8)
        .collect();

    let scenarios = [
        ("Clean LAN (0%)", 0.00f64, 1.0f64),
        ("Mild Random (2%, Lb=1.2)", 0.02, 1.2),
        ("Wi-Fi Burst (5%, Lb=3.0)", 0.05, 3.0),
        ("Heavy Burst (10%, Lb=4.0)", 0.10, 4.0),
    ];

    println!(
        "=== Kagami Cross-Layer QUIC Transport Ablation (60fps, {} KiB/frame, RTT={:.1}ms, {} frames/run) ===",
        frame_bytes / 1024,
        rtt_ms,
        frames
    );
    println!(
        "{:<26} {:<20} {:>7} {:>7} {:>7} {:>9} {:>9}",
        "Channel", "Mode", "P50ms", "P95ms", "P99ms", "Stall%", "FEC%"
    );

    for (s_idx, &(label, loss, burst)) in scenarios.iter().enumerate() {
        let seed_base = 0x51a7_u64.wrapping_add((s_idx as u64) * 10_007);

        // 1. Reliable TCP/Stream (RDP / KRDP / RustDesk HoL model)
        {
            let mut ch = GilbertElliottChannel::new(loss, burst, seed_base);
            let mut lats = Vec::with_capacity(frames);
            let mut stalls = 0usize;
            let mut hol_backlog_ms = 0.0f64;
            let k = frame_bytes.div_ceil(DEFAULT_MAX_SHARD_BYTES);
            for _ in 0..frames {
                let mut drops = 0usize;
                for _ in 0..k {
                    if ch.step_is_dropped() {
                        drops += 1;
                    }
                }
                let jitter = ch.next_f64() * 1.5;
                if drops > 0 {
                    // TCP retransmission adds 1..2 RTT + queues subsequent frames behind HoL!
                    let retx_rounds = if drops >= 4 { 2.0 } else { 1.0 };
                    hol_backlog_ms = (hol_backlog_ms + retx_rounds * rtt_ms).min(180.0);
                    stalls += 1;
                } else {
                    hol_backlog_ms = (hol_backlog_ms - frame_interval_ms * 0.5).max(0.0);
                }
                lats.push(base_one_way_ms + jitter + hol_backlog_ms);
            }
            lats.sort_by(|a, b| a.total_cmp(b));
            println!(
                "{:<26} {:<20} {:>7.1} {:>7.1} {:>7.1} {:>8.1}% {:>8.1}%",
                label,
                "TCP/Reliable (RDP)",
                percentile(&lats, 0.50),
                percentile(&lats, 0.95),
                percentile(&lats, 0.99),
                (stalls as f64) * 100.0 / (frames as f64),
                0.0
            );
        }

        // 2. Unprotected UDP + PLI/NACK (Naive UDP)
        {
            let mut ch = GilbertElliottChannel::new(loss, burst, seed_base);
            let mut lats = Vec::with_capacity(frames);
            let mut stalls = 0usize;
            let mut gop_broken_frames = 0usize;
            let k = frame_bytes.div_ceil(DEFAULT_MAX_SHARD_BYTES);
            for _ in 0..frames {
                let mut dropped = false;
                for _ in 0..k {
                    if ch.step_is_dropped() {
                        dropped = true;
                    }
                }
                let jitter = ch.next_f64() * 1.5;
                if dropped {
                    stalls += 1;
                    gop_broken_frames = 2; // Waiting for PLI -> IDR round-trip
                    lats.push(base_one_way_ms + jitter + rtt_ms * 1.8);
                } else if gop_broken_frames > 0 {
                    gop_broken_frames -= 1;
                    stalls += 1;
                    lats.push(base_one_way_ms + jitter + frame_interval_ms);
                } else {
                    lats.push(base_one_way_ms + jitter);
                }
            }
            lats.sort_by(|a, b| a.total_cmp(b));
            println!(
                "{:<26} {:<20} {:>7.1} {:>7.1} {:>7.1} {:>8.1}% {:>8.1}%",
                "",
                "UDP+PLI (No FEC)",
                percentile(&lats, 0.50),
                percentile(&lats, 0.95),
                percentile(&lats, 0.99),
                (stalls as f64) * 100.0 / (frames as f64),
                0.0
            );
        }

        // 3. Fixed 15% RS-FEC UDP
        {
            let mut ch = GilbertElliottChannel::new(loss, burst, seed_base);
            let mut lats = Vec::with_capacity(frames);
            let mut stalls = 0usize;
            let shards = encode_frame_fec(1, &payload, DEFAULT_MAX_SHARD_BYTES, 15)?;
            for _ in 0..frames {
                let mut recv = Vec::with_capacity(shards.len());
                for s in &shards {
                    if !ch.step_is_dropped() {
                        recv.push(s.clone());
                    }
                }
                let jitter = ch.next_f64() * 1.5;
                let ok = decode_frame_fec(&recv)?.is_some();
                if ok {
                    lats.push(base_one_way_ms + jitter + 0.4);
                } else {
                    stalls += 1;
                    lats.push(base_one_way_ms + jitter + rtt_ms * 1.6);
                }
            }
            lats.sort_by(|a, b| a.total_cmp(b));
            println!(
                "{:<26} {:<20} {:>7.1} {:>7.1} {:>7.1} {:>8.1}% {:>8.1}%",
                "",
                "Fixed-15% RS-FEC",
                percentile(&lats, 0.50),
                percentile(&lats, 0.95),
                percentile(&lats, 0.99),
                (stalls as f64) * 100.0 / (frames as f64),
                15.0
            );
        }

        // 4. Kagami Cross-Layer QUIC (Gilbert-Elliott Adaptive RS-FEC + Temporal SVC T2 Drop)
        {
            let mut ch = GilbertElliottChannel::new(loss, burst, seed_base);
            let mut sched = CrossLayerScheduler::new(true);
            // Warm up estimator with channel feedback
            for _ in 0..6 {
                let _ = sched.on_feedback(24_000, loss * 100.0, burst, rtt_ms);
            }
            let k = frame_bytes.div_ceil(DEFAULT_MAX_SHARD_BYTES);
            let mut lats = Vec::with_capacity(frames);
            let mut stalls = 0usize;
            let mut fec_sum = 0u64;

            for f in 0..frames {
                // Temporal SVC pattern: every 2nd frame is T2 (disposable), every 8th is T0 (base)
                let tier = if f % 8 == 0 {
                    FrameSemanticTier::KeyOrBaseLayer
                } else if f % 2 == 1 {
                    FrameSemanticTier::DisposableInter
                } else {
                    FrameSemanticTier::ReferenceInter
                };
                let dec = sched.decide(24_000, tier, k, rtt_ms);
                fec_sum += u64::from(dec.fec_overhead_pct);
                let shards = encode_frame_fec(
                    f as u64,
                    &payload,
                    DEFAULT_MAX_SHARD_BYTES,
                    dec.fec_overhead_pct,
                )?;
                let mut recv = Vec::with_capacity(shards.len());
                for s in &shards {
                    if !ch.step_is_dropped() {
                        recv.push(s.clone());
                    }
                }
                let jitter = ch.next_f64() * 1.5;
                let ok = decode_frame_fec(&recv)?.is_some();
                if ok {
                    let fec_ms = if dec.fec_overhead_pct > 0 { 0.4 } else { 0.0 };
                    lats.push(base_one_way_ms + jitter + fec_ms);
                } else if tier == FrameSemanticTier::DisposableInter {
                    // T2 disposable drop: zero reference chain break, zero PLI stall!
                    lats.push(base_one_way_ms + jitter + frame_interval_ms * 0.5);
                } else {
                    stalls += 1;
                    lats.push(base_one_way_ms + jitter + rtt_ms * 1.4);
                }
            }
            lats.sort_by(|a, b| a.total_cmp(b));
            println!(
                "{:<26} {:<20} {:>7.1} {:>7.1} {:>7.1} {:>8.1}% {:>8.1}%",
                "",
                "Kagami Cross-Layer",
                percentile(&lats, 0.50),
                percentile(&lats, 0.95),
                percentile(&lats, 0.99),
                (stalls as f64) * 100.0 / (frames as f64),
                (fec_sum as f64) / (frames as f64)
            );
        }
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gilbert_elliott_scales_fec_with_burst_length_and_zeroes_on_clean_lan() {
        let mut sched = CrossLayerScheduler::new(true);

        // Clean LAN -> 0% FEC, reliable stream, 100% budget to video
        let clean = sched.on_feedback(30_000, 0.0, 1.0, 4.0);
        assert!(!clean.use_datagram_fec);
        assert_eq!(clean.fec_overhead_pct, 0);
        assert_eq!(clean.video_bitrate_kbps, 30_000);

        // Bursty Wi-Fi (5% loss, mean burst length 3.5) -> auto-engages Datagram RS-FEC
        let mut last = clean;
        for _ in 0..4 {
            last = sched.on_feedback(30_000, 5.0, 3.5, 12.0);
        }
        assert!(last.use_datagram_fec);
        assert!(last.fec_overhead_pct >= 20);
        assert_eq!(last.video_bitrate_kbps + last.fec_bitrate_kbps, 30_000);
        assert!(last.video_bitrate_kbps < 26_000);

        // Keyframe/T0 gets stricter parity than Disposable T2
        let key_dec = sched.decide(30_000, FrameSemanticTier::KeyOrBaseLayer, 32, 12.0);
        let disp_dec = sched.decide(30_000, FrameSemanticTier::DisposableInter, 32, 12.0);
        assert!(key_dec.fec_overhead_pct > disp_dec.fec_overhead_pct);
    }
}
