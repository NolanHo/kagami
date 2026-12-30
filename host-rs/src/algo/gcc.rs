// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Delay-gradient adaptive bitrate controller (mini-GCC).
//!
//! Inspired by WebRTC's Google Congestion Control (RFC 8298 / draft-ietf-rmcat-gcc),
//! [`MiniGccController`] monitors inter-arrival one-way delay gradients, RTT inflation
//! above the baseline LAN floor, and client-reported packet loss to smoothly steer
//! the hardware VA-API encoder bitrate without triggering Wi-Fi bufferbloat.

use std::time::{Duration, Instant};

/// Congestion signal produced by the delay-gradient overuse detector.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CongestionState {
    Underusing,
    Normal,
    Overusing,
}

impl CongestionState {
    /// Short ASCII label suitable for wire telemetry and HUD display.
    pub fn as_str(&self) -> &'static str {
        match self {
            CongestionState::Underusing => "underusing",
            CongestionState::Normal => "normal",
            CongestionState::Overusing => "overusing",
        }
    }
}

/// Periodic client network telemetry fed into [`MiniGccController`].
#[derive(Debug, Clone, Copy)]
pub struct NetworkFeedbackSample {
    pub rtt_ms: f64,
    pub delay_gradient_ms: f64,
    pub packet_loss_pct: f64,
    pub now: Instant,
}

/// Output decision returned after ingesting a [`NetworkFeedbackSample`].
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RateControlDecision {
    pub state: CongestionState,
    pub target_bitrate_kbps: u32,
    pub bitrate_changed: bool,
    pub recommended_fec_pct: u8,
}

/// Delay-gradient AIMD bitrate controller with adaptive overuse threshold.
pub struct MiniGccController {
    min_kbps: u32,
    max_kbps: u32,
    current_kbps: u32,
    smoothed_gradient_ms: f64,
    overuse_threshold_ms: f64,
    baseline_rtt_ms: Option<f64>,
    overuse_since: Option<Instant>,
    last_decrease: Option<Instant>,
    last_update: Instant,
    state: CongestionState,
    fec_overhead_pct: u8,
}

impl MiniGccController {
    /// Creates a new mini-GCC controller bounded to `[min_kbps, max_kbps]`.
    pub fn new(initial_kbps: u32, min_kbps: u32, max_kbps: u32, now: Instant) -> Self {
        let lo = min_kbps.max(1_000);
        let hi = max_kbps.max(lo);
        let cur = initial_kbps.clamp(lo, hi);
        Self {
            min_kbps: lo,
            max_kbps: hi,
            current_kbps: cur,
            smoothed_gradient_ms: 0.0,
            overuse_threshold_ms: 8.0,
            baseline_rtt_ms: None,
            overuse_since: None,
            last_decrease: None,
            last_update: now,
            state: CongestionState::Normal,
            fec_overhead_pct: 0,
        }
    }

    /// Current encoder bitrate target in kbps.
    #[allow(dead_code)]
    pub fn current_bitrate_kbps(&self) -> u32 {
        self.current_kbps
    }

    /// Current congestion state.
    #[allow(dead_code)]
    pub fn state(&self) -> CongestionState {
        self.state
    }

    /// Ingests a network feedback sample and computes an updated encoder bitrate target.
    pub fn on_feedback(&mut self, sample: NetworkFeedbackSample) -> RateControlDecision {
        let dt_sec = sample
            .now
            .saturating_duration_since(self.last_update)
            .as_secs_f64()
            .clamp(0.05, 5.0);
        self.last_update = sample.now;

        // Track minimum LAN RTT baseline with very slow upward drift for topology shifts.
        if sample.rtt_ms > 0.1 {
            self.baseline_rtt_ms = Some(match self.baseline_rtt_ms {
                None => sample.rtt_ms,
                Some(base) if sample.rtt_ms < base => sample.rtt_ms,
                Some(base) => base + (sample.rtt_ms - base) * 0.01 * dt_sec,
            });
        }

        // Exponentially smooth the inter-arrival delay gradient (Kalman-like trend filter).
        const ALPHA: f64 = 0.25;
        self.smoothed_gradient_ms =
            ALPHA * sample.delay_gradient_ms + (1.0 - ALPHA) * self.smoothed_gradient_ms;

        // Detect sustained queue buildup via delay gradient, RTT inflation, or packet loss.
        let rtt_inflated = self
            .baseline_rtt_ms
            .map(|base| sample.rtt_ms > (base * 2.5 + 14.0))
            .unwrap_or(false);
        let severe_loss = sample.packet_loss_pct >= 2.5;

        let signal = if severe_loss
            || rtt_inflated
            || self.smoothed_gradient_ms > self.overuse_threshold_ms
        {
            let first_over = *self.overuse_since.get_or_insert(sample.now);
            if severe_loss
                || rtt_inflated
                || sample.now.saturating_duration_since(first_over) >= Duration::from_millis(100)
            {
                CongestionState::Overusing
            } else {
                CongestionState::Normal
            }
        } else if self.smoothed_gradient_ms < -self.overuse_threshold_ms {
            self.overuse_since = None;
            CongestionState::Underusing
        } else {
            self.overuse_since = None;
            CongestionState::Normal
        };

        // Adapt overuse threshold slowly toward |smoothed_gradient| (WebRTC dynamic gamma).
        let diff = self.smoothed_gradient_ms.abs() - self.overuse_threshold_ms;
        let k = if diff < 0.0 { 0.0005 } else { 0.008 };
        self.overuse_threshold_ms =
            (self.overuse_threshold_ms + k * diff * (dt_sec * 1000.0)).clamp(5.0, 25.0);

        self.state = signal;
        let prev_kbps = self.current_kbps;

        match signal {
            CongestionState::Overusing => {
                let cooldown_ok = self
                    .last_decrease
                    .map(|t| sample.now.saturating_duration_since(t) >= Duration::from_millis(700))
                    .unwrap_or(true);
                if cooldown_ok {
                    let factor = if sample.packet_loss_pct >= 5.0 {
                        0.78
                    } else {
                        0.85
                    };
                    let reduced = ((self.current_kbps as f64) * factor).round() as u32;
                    self.current_kbps = reduced.clamp(self.min_kbps, self.max_kbps);
                    self.last_decrease = Some(sample.now);
                }
            }
            CongestionState::Normal => {
                // Smooth AIMD ramp-up (+8% per second, min +250 kbps/s) once out of backoff hold.
                let hold_clear = self
                    .last_decrease
                    .map(|t| sample.now.saturating_duration_since(t) >= Duration::from_millis(1200))
                    .unwrap_or(true);
                if hold_clear && self.current_kbps < self.max_kbps {
                    let mult_inc = (self.current_kbps as f64) * 0.08 * dt_sec;
                    let add_inc = 250.0 * dt_sec;
                    let next = self.current_kbps + mult_inc.max(add_inc).round() as u32;
                    self.current_kbps = next.min(self.max_kbps);
                }
            }
            CongestionState::Underusing => {
                // Queue is draining; hold steady until gradient returns to normal.
            }
        }

        // Map loss rate to adaptive Reed-Solomon FEC parity overhead.
        self.fec_overhead_pct = if sample.packet_loss_pct < 0.5 {
            0
        } else if sample.packet_loss_pct < 2.0 {
            10
        } else if sample.packet_loss_pct < 5.0 {
            18
        } else {
            25
        };

        // Emit encoder update only when delta >= 400 kbps (avoids churning VA-API RC).
        let changed = self.current_kbps.abs_diff(prev_kbps) >= 400
            || (self.current_kbps != prev_kbps
                && (self.current_kbps == self.min_kbps || self.current_kbps == self.max_kbps));

        RateControlDecision {
            state: self.state,
            target_bitrate_kbps: self.current_kbps,
            bitrate_changed: changed,
            recommended_fec_pct: self.fec_overhead_pct,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn backs_off_on_delay_gradient_and_recovers_when_clean() {
        let t0 = Instant::now();
        let mut gcc = MiniGccController::new(16_000, 4_000, 24_000, t0);

        // Clean baseline establishment
        let d0 = gcc.on_feedback(NetworkFeedbackSample {
            rtt_ms: 4.5,
            delay_gradient_ms: 0.2,
            packet_loss_pct: 0.0,
            now: t0 + Duration::from_millis(500),
        });
        assert_eq!(d0.state, CongestionState::Normal);
        assert!(d0.target_bitrate_kbps > 16_000);

        // Sustained positive delay gradient + RTT spike -> Overusing multiplicative decrease
        let _ = gcc.on_feedback(NetworkFeedbackSample {
            rtt_ms: 38.0,
            delay_gradient_ms: 18.0,
            packet_loss_pct: 0.0,
            now: t0 + Duration::from_millis(1_000),
        });
        let d_over = gcc.on_feedback(NetworkFeedbackSample {
            rtt_ms: 45.0,
            delay_gradient_ms: 22.0,
            packet_loss_pct: 1.0,
            now: t0 + Duration::from_millis(1_800),
        });
        assert_eq!(d_over.state, CongestionState::Overusing);
        assert!(d_over.target_bitrate_kbps < 15_000);
        assert_eq!(d_over.recommended_fec_pct, 10);

        // Clean link afterwards smoothly ramps back up without exceeding ceiling
        let mut last = d_over.target_bitrate_kbps;
        for step in 1..=20u64 {
            let d = gcc.on_feedback(NetworkFeedbackSample {
                rtt_ms: 4.8,
                delay_gradient_ms: 0.0,
                packet_loss_pct: 0.0,
                now: t0 + Duration::from_millis(2_000 + step * 500),
            });
            assert!(d.target_bitrate_kbps >= last);
            assert!(d.target_bitrate_kbps <= 24_000);
            last = d.target_bitrate_kbps;
        }
        assert!(last > 20_000);
    }

    #[test]
    fn clamps_to_minimum_under_heavy_loss() {
        let t0 = Instant::now();
        let mut gcc = MiniGccController::new(10_000, 4_000, 20_000, t0);
        for step in 1..=15u64 {
            let d = gcc.on_feedback(NetworkFeedbackSample {
                rtt_ms: 80.0,
                delay_gradient_ms: 25.0,
                packet_loss_pct: 8.0,
                now: t0 + Duration::from_secs(step),
            });
            assert_eq!(d.recommended_fec_pct, 25);
        }
        assert_eq!(gcc.current_bitrate_kbps(), 4_000);
    }
}
