// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Systematic Reed-Solomon erasure coding over GF(2^8) for QUIC Datagrams (RFC 9221).
//!
//! Uses a Cauchy parity matrix (`1 / (x_i ^ y_j)`) over GF(2^8) with primitive
//! polynomial `x^8 + x^4 + x^3 + x^2 + 1` (`0x11d`). Because every square submatrix
//! of a Cauchy matrix is guaranteed invertible, **any** `k` received shards out of
//! `k + m` reconstruct the exact original video frame with zero retransmission RTT.
//!
//! Wire format for QUIC Datagram (`stream_type = 0x20`):
//! ```text
//! [u8 0x20][u64_be frame_id][u16_be shard_idx][u16_be data_shards]
//! [u16_be parity_shards][u32_be frame_len][payload bytes...]
//! ```

use std::collections::HashMap;
use std::time::Instant;

use anyhow::{bail, Result};
use bytes::{BufMut, Bytes, BytesMut};

/// Discriminator byte for RFC 9221 QUIC Datagram FEC video shards.
pub const DATAGRAM_FEC_VIDEO: u8 = 0x20;

/// Fixed header size (bytes) of a serialized FEC datagram shard.
pub const FEC_DATAGRAM_HEADER_LEN: usize = 19;

/// Default maximum payload per UDP/QUIC datagram shard (safe beneath 1200B QUIC MTU).
pub const DEFAULT_MAX_SHARD_BYTES: usize = 1_100;

/// GF(2^8) lookup tables generated at compile time with primitive polynomial `0x11d`.
struct Gf256 {
    exp: [u8; 512],
    log: [u8; 256],
}

const GF: Gf256 = build_gf256();

const fn build_gf256() -> Gf256 {
    let mut exp = [0u8; 512];
    let mut log = [0u8; 256];
    let mut x: u16 = 1;
    let mut i = 0usize;
    while i < 255 {
        exp[i] = x as u8;
        exp[i + 255] = x as u8;
        log[x as usize] = i as u8;
        x <<= 1;
        if (x & 0x100) != 0 {
            x ^= 0x11d;
        }
        i += 1;
    }
    exp[510] = exp[0];
    exp[511] = exp[1];
    Gf256 { exp, log }
}

#[inline]
fn gf_mul(a: u8, b: u8) -> u8 {
    if a == 0 || b == 0 {
        0
    } else {
        GF.exp[usize::from(GF.log[usize::from(a)]) + usize::from(GF.log[usize::from(b)])]
    }
}

#[inline]
fn gf_inv(a: u8) -> u8 {
    debug_assert!(a != 0, "cannot invert zero in GF(2^8)");
    GF.exp[255 - usize::from(GF.log[usize::from(a)])]
}

#[inline]
fn cauchy_entry(parity_row: usize, data_col: usize, data_shards: usize) -> u8 {
    // Disjoint elements: x_i = data_shards + parity_row, y_j = data_col.
    let denom = ((data_shards + parity_row) ^ data_col) as u8;
    gf_inv(denom)
}

/// A single systematic data or parity shard belonging to a video frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FecShard {
    pub frame_id: u64,
    pub shard_idx: u16,
    pub data_shards: u16,
    pub parity_shards: u16,
    pub frame_len: u32,
    pub payload: Bytes,
}

impl FecShard {
    /// Serializes this shard into the `0x20` QUIC Datagram wire representation.
    pub fn encode_datagram(&self) -> Bytes {
        let mut buf = BytesMut::with_capacity(FEC_DATAGRAM_HEADER_LEN + self.payload.len());
        buf.put_u8(DATAGRAM_FEC_VIDEO);
        buf.put_u64(self.frame_id);
        buf.put_u16(self.shard_idx);
        buf.put_u16(self.data_shards);
        buf.put_u16(self.parity_shards);
        buf.put_u32(self.frame_len);
        buf.put_slice(&self.payload);
        buf.freeze()
    }

    /// Parses a `0x20` QUIC Datagram payload into an [`FecShard`].
    pub fn decode_datagram(raw: &[u8]) -> Result<Self> {
        if raw.len() < FEC_DATAGRAM_HEADER_LEN {
            bail!("FEC datagram shorter than header ({} bytes)", raw.len());
        }
        if raw[0] != DATAGRAM_FEC_VIDEO {
            bail!("unexpected datagram type 0x{:02x}", raw[0]);
        }
        let frame_id = u64::from_be_bytes(raw[1..9].try_into().unwrap());
        let shard_idx = u16::from_be_bytes(raw[9..11].try_into().unwrap());
        let data_shards = u16::from_be_bytes(raw[11..13].try_into().unwrap());
        let parity_shards = u16::from_be_bytes(raw[13..15].try_into().unwrap());
        let frame_len = u32::from_be_bytes(raw[15..19].try_into().unwrap());
        if data_shards == 0 || usize::from(data_shards) + usize::from(parity_shards) > 255 {
            bail!("invalid RS({data_shards}, {parity_shards}) parameters");
        }
        Ok(Self {
            frame_id,
            shard_idx,
            data_shards,
            parity_shards,
            frame_len,
            payload: Bytes::copy_from_slice(&raw[FEC_DATAGRAM_HEADER_LEN..]),
        })
    }
}

/// Encodes an arbitrary frame payload into `k` systematic data shards + `m` Cauchy parity shards.
pub fn encode_frame_fec(
    frame_id: u64,
    frame_bytes: &[u8],
    max_shard_bytes: usize,
    parity_overhead_pct: u8,
) -> Result<Vec<FecShard>> {
    if frame_bytes.is_empty() {
        bail!("cannot FEC-encode an empty frame");
    }
    let shard_cap = max_shard_bytes.max(64);
    let k = frame_bytes.len().div_ceil(shard_cap);
    if k == 0 || k > 200 {
        // Dynamically widen shard size if a giant frame would exceed GF(2^8) limit.
        let adj_cap = frame_bytes.len().div_ceil(200);
        return encode_frame_fec(frame_id, frame_bytes, adj_cap, parity_overhead_pct);
    }

    let m = if parity_overhead_pct == 0 {
        0
    } else {
        (((k * usize::from(parity_overhead_pct)).div_ceil(100)).max(1)).min(255 - k)
    };
    let shard_len = frame_bytes.len().div_ceil(k);

    // Build k equal-length padded data shards.
    let mut data_bufs: Vec<Vec<u8>> = Vec::with_capacity(k);
    for idx in 0..k {
        let start = idx * shard_len;
        let end = (start + shard_len).min(frame_bytes.len());
        let mut s = vec![0u8; shard_len];
        if start < frame_bytes.len() {
            s[..(end - start)].copy_from_slice(&frame_bytes[start..end]);
        }
        data_bufs.push(s);
    }

    let mut out = Vec::with_capacity(k + m);
    for (i, d) in data_bufs.iter().enumerate() {
        out.push(FecShard {
            frame_id,
            shard_idx: i as u16,
            data_shards: k as u16,
            parity_shards: m as u16,
            frame_len: frame_bytes.len() as u32,
            payload: Bytes::copy_from_slice(d),
        });
    }

    // Generate m parity shards using Cauchy linear combinations over GF(2^8).
    for p in 0..m {
        let mut parity = vec![0u8; shard_len];
        for (j, d) in data_bufs.iter().enumerate() {
            let coeff = cauchy_entry(p, j, k);
            for (dst, &src) in parity.iter_mut().zip(d.iter()) {
                *dst ^= gf_mul(coeff, src);
            }
        }
        out.push(FecShard {
            frame_id,
            shard_idx: (k + p) as u16,
            data_shards: k as u16,
            parity_shards: m as u16,
            frame_len: frame_bytes.len() as u32,
            payload: Bytes::from(parity),
        });
    }

    Ok(out)
}

/// Reconstructs the original frame from any `k` received shards (`data` or `parity`).
pub fn decode_frame_fec(shards: &[FecShard]) -> Result<Option<Bytes>> {
    let first = match shards.first() {
        Some(s) => s,
        None => return Ok(None),
    };
    let k = usize::from(first.data_shards);
    let m = usize::from(first.parity_shards);
    let frame_len = first.frame_len as usize;
    let shard_len = first.payload.len();
    if k == 0 || shard_len == 0 || shards.len() < k {
        return Ok(None);
    }

    // Deduplicate shards by shard_idx.
    let mut by_idx: HashMap<usize, &[u8]> = HashMap::with_capacity(k);
    for s in shards {
        let idx = usize::from(s.shard_idx);
        if idx < k + m && s.payload.len() == shard_len {
            by_idx.entry(idx).or_insert(&s.payload);
        }
    }
    if by_idx.len() < k {
        return Ok(None);
    }

    // Zero-cost fast path: all k systematic data shards arrived intact!
    if (0..k).all(|i| by_idx.contains_key(&i)) {
        let mut out = Vec::with_capacity(frame_len);
        for i in 0..k {
            out.extend_from_slice(by_idx[&i]);
        }
        out.truncate(frame_len);
        return Ok(Some(Bytes::from(out)));
    }

    // Pick exactly k distinct received shards and invert their k×k encoding submatrix.
    let mut selected: Vec<(usize, &[u8])> = by_idx.into_iter().collect();
    selected.sort_by_key(|(idx, _)| *idx);
    selected.truncate(k);

    let mut mat = vec![vec![0u8; k]; k];
    let mut inv = vec![vec![0u8; k]; k];
    for row in 0..k {
        inv[row][row] = 1;
        let s_idx = selected[row].0;
        if s_idx < k {
            mat[row][s_idx] = 1;
        } else {
            let p_row = s_idx - k;
            for (col, cell) in mat[row].iter_mut().enumerate().take(k) {
                *cell = cauchy_entry(p_row, col, k);
            }
        }
    }

    // Gauss-Jordan elimination in GF(2^8).
    for col in 0..k {
        let pivot = (col..k)
            .find(|&r| mat[r][col] != 0)
            .ok_or_else(|| anyhow::anyhow!("singular FEC matrix (unexpected for Cauchy)"))?;
        if pivot != col {
            mat.swap(col, pivot);
            inv.swap(col, pivot);
        }
        let inv_diag = gf_inv(mat[col][col]);
        for j in 0..k {
            mat[col][j] = gf_mul(mat[col][j], inv_diag);
            inv[col][j] = gf_mul(inv[col][j], inv_diag);
        }
        for row in 0..k {
            if row == col {
                continue;
            }
            let factor = mat[row][col];
            if factor != 0 {
                for j in 0..k {
                    mat[row][j] ^= gf_mul(factor, mat[col][j]);
                    inv[row][j] ^= gf_mul(factor, inv[col][j]);
                }
            }
        }
    }

    // Multiply inv * received_shards to recover original k data shards.
    let mut recovered = vec![0u8; k * shard_len];
    for row in 0..k {
        let dst = &mut recovered[row * shard_len..(row + 1) * shard_len];
        for col in 0..k {
            let coeff = inv[row][col];
            if coeff == 0 {
                continue;
            }
            let src = selected[col].1;
            for (d, &s) in dst.iter_mut().zip(src.iter()) {
                *d ^= gf_mul(coeff, s);
            }
        }
    }
    recovered.truncate(frame_len);
    Ok(Some(Bytes::from(recovered)))
}

/// Runs a deterministic Wi-Fi packet-loss benchmark comparing RS-FEC vs NACK retransmission.
pub fn run_fec_benchmark() -> Result<()> {
    let frame_size = 64 * 1024; // Typical 64 KB 900p60 HEVC P/I frame
    let payload: Vec<u8> = (0..frame_size)
        .map(|i| ((i * 131 + 17) & 0xff) as u8)
        .collect();
    let trials = 120u64;

    println!("=== Kagami v0.3 Reed-Solomon GF(2^8) FEC vs NACK Benchmark ===");
    println!(
        "Frame size: {} KiB, max shard: {} B, trials/scenario: {trials}",
        frame_size / 1024,
        DEFAULT_MAX_SHARD_BYTES
    );
    println!(
        "{:<10} {:<10} {:<14} {:<14} {:<14} {:<16}",
        "Loss%", "FEC%", "Enc (MB/s)", "Dec (MB/s)", "FEC Recovery", "NACK Extra RTT"
    );

    for &(loss_pct, fec_pct) in &[(1u8, 10u8), (5u8, 18u8), (10u8, 25u8)] {
        let mut enc_total_ns = 0u128;
        let mut dec_total_ns = 0u128;
        let mut recovered_ok = 0u64;
        let mut nack_stalls = 0u64;
        let mut rng: u64 = 0x9e37_79b9_7f4a_7c15 ^ u64::from(loss_pct);

        for f in 0..trials {
            let t0 = Instant::now();
            let shards = encode_frame_fec(f, &payload, DEFAULT_MAX_SHARD_BYTES, fec_pct)?;
            enc_total_ns += t0.elapsed().as_nanos();

            let mut received = Vec::with_capacity(shards.len());
            let mut dropped_data = false;
            for s in shards {
                // Simple xorshift64* PRNG for reproducible loss simulation
                rng ^= rng >> 12;
                rng ^= rng << 25;
                rng ^= rng >> 27;
                let r = (rng.wrapping_mul(0x2545_f491_4f6c_1dd1) >> 32) % 100;
                if r < u64::from(loss_pct) {
                    if s.shard_idx < s.data_shards {
                        dropped_data = true;
                    }
                    continue;
                }
                let wire = s.encode_datagram();
                if let Ok(parsed) = FecShard::decode_datagram(&wire) {
                    received.push(parsed);
                }
            }
            if dropped_data {
                nack_stalls += 1;
            }

            let t1 = Instant::now();
            if let Some(rec) = decode_frame_fec(&received)? {
                dec_total_ns += t1.elapsed().as_nanos();
                if rec.as_ref() == payload.as_slice() {
                    recovered_ok += 1;
                }
            }
        }

        let total_mb = (frame_size as f64 * trials as f64) / (1024.0 * 1024.0);
        let enc_mbs = total_mb / (enc_total_ns as f64 / 1e9).max(1e-6);
        let dec_mbs = total_mb / (dec_total_ns as f64 / 1e9).max(1e-6);
        println!(
            "{:<10} {:<10} {:<14.1} {:<14.1} {:<14} {}/{} frames",
            format!("{loss_pct}%"),
            format!("{fec_pct}%"),
            enc_mbs,
            dec_mbs,
            format!("{:.1}%", (recovered_ok as f64) * 100.0 / (trials as f64)),
            nack_stalls,
            trials
        );
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recovers_arbitrary_data_and_parity_losses_byte_for_byte() {
        let original: Vec<u8> = (0..18_321).map(|i| ((i * 73 + 9) & 0xff) as u8).collect();
        let shards = encode_frame_fec(42, &original, 1_100, 25).unwrap();
        let k = usize::from(shards[0].data_shards);
        let m = usize::from(shards[0].parity_shards);
        assert!(m >= 4);

        // Drop the first m systematic data shards!
        let remaining: Vec<FecShard> = shards.iter().skip(m).cloned().collect();
        assert_eq!(remaining.len(), k);
        let recovered = decode_frame_fec(&remaining).unwrap().unwrap();
        assert_eq!(recovered.as_ref(), original.as_slice());

        // Wire datagram roundtrip check
        let wire = shards[0].encode_datagram();
        let parsed = FecShard::decode_datagram(&wire).unwrap();
        assert_eq!(parsed, shards[0]);
    }

    #[test]
    fn returns_none_when_losses_exceed_parity_budget() {
        let original = vec![0xABu8; 4_500];
        let shards = encode_frame_fec(7, &original, 1_100, 20).unwrap();
        let k = usize::from(shards[0].data_shards);
        let too_few = &shards[..(k - 1)];
        assert!(decode_frame_fec(too_few).unwrap().is_none());
    }
}
