// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

#![cfg_attr(target_os = "windows", allow(dead_code))]

//! Safe Rust FFI wrapper over `csrc/kagami_va_enc.c` providing native 32-region
//! VA-API hardware ROI (`VAEncMiscParameterTypeROI`), GPU BT.709 VPP CSC,
//! and zero-copy DRM_PRIME_2 DMA-BUF encoding on AMD VCN / Intel QSV.

use anyhow::{anyhow, Result};
use bytes::Bytes;

/// Single hardware ROI bounding box with fractional QP offset (`qoffset_num / qoffset_den`).
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VaRoiBox {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
    pub qoffset_num: i32,
    pub qoffset_den: i32,
}

/// Multi-plane Linux DRM_PRIME_2 DMA-BUF descriptor (supports AMD RDNA3 DCC multi-plane).
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct VaDmabufDesc {
    pub fds: [i32; 4],
    pub offsets: [u32; 4],
    pub strides: [u32; 4],
    pub n_planes: u32,
    pub drm_fourcc: u32,
    pub modifier: u64,
}

/// Output packet produced by [`VaRoiEncoder`].
pub struct EncodedVaFrame {
    pub data: Bytes,
    pub is_keyframe: bool,
}

#[cfg(has_va_roi_enc)]
mod ffi {
    use super::{VaDmabufDesc, VaRoiBox};
    use std::ffi::c_char;

    #[repr(C)]
    pub struct KagamiVaEncoder {
        _private: [u8; 0],
    }

    extern "C" {
        pub fn kagami_va_create(
            drm_device: *const c_char,
            width: i32,
            height: i32,
            fps: i32,
            codec_id: i32,
            bitrate_kbps: i32,
        ) -> *mut KagamiVaEncoder;

        pub fn kagami_va_destroy(e: *mut KagamiVaEncoder);

        pub fn kagami_va_set_bitrate(e: *mut KagamiVaEncoder, bitrate_kbps: i32) -> i32;

        pub fn kagami_va_encode_cpu(
            e: *mut KagamiVaEncoder,
            pixels: *const u8,
            stride: i32,
            is_rgbx: i32,
            rois: *const VaRoiBox,
            num_rois: i32,
            force_idr: i32,
            out_data: *mut *mut u8,
            out_len: *mut i32,
            out_is_keyframe: *mut i32,
        ) -> i32;

        pub fn kagami_va_encode_dmabuf(
            e: *mut KagamiVaEncoder,
            dma: *const VaDmabufDesc,
            rois: *const VaRoiBox,
            num_rois: i32,
            force_idr: i32,
            out_data: *mut *mut u8,
            out_len: *mut i32,
            out_is_keyframe: *mut i32,
        ) -> i32;
    }
}

/// Hardware VA-API encoder with native 32-region per-frame ROI and DMA-BUF zero-copy input.
pub struct VaRoiEncoder {
    #[cfg(has_va_roi_enc)]
    raw: *mut ffi::KagamiVaEncoder,
    width: u32,
    height: u32,
    codec_id: i32,
}

// SAFETY: `KagamiVaEncoder` is owned exclusively by a single encoder thread at a time.
unsafe impl Send for VaRoiEncoder {}

impl VaRoiEncoder {
    /// Returns `true` when compiled with native `libavcodec + libva` ROI hardware support.
    pub const fn is_supported() -> bool {
        cfg!(has_va_roi_enc)
    }

    /// Creates a new VA-API hardware encoder (`codec_id`: `0=h264`, `1=hevc`, `3=av1`).
    pub fn new(
        drm_device: &str,
        width: u32,
        height: u32,
        fps: u32,
        codec_id: i32,
        bitrate_kbps: u32,
    ) -> Result<Self> {
        #[cfg(has_va_roi_enc)]
        {
            let c_dev = std::ffi::CString::new(drm_device)?;
            let raw = unsafe {
                ffi::kagami_va_create(
                    c_dev.as_ptr(),
                    width as i32,
                    height as i32,
                    fps as i32,
                    codec_id,
                    bitrate_kbps as i32,
                )
            };
            if raw.is_null() {
                return Err(anyhow!(
                    "kagami_va_create failed for {drm_device} {width}x{height}@{fps} codec={codec_id}"
                ));
            }
            Ok(Self {
                raw,
                width,
                height,
                codec_id,
            })
        }
        #[cfg(not(has_va_roi_enc))]
        {
            let _ = (drm_device, width, height, fps, codec_id, bitrate_kbps);
            Err(anyhow!("built without native libavcodec+libva ROI support"))
        }
    }

    pub fn width(&self) -> u32 {
        self.width
    }

    pub fn height(&self) -> u32 {
        self.height
    }

    pub fn codec_id(&self) -> i32 {
        self.codec_id
    }

    /// Live-updates target bitrate in kbps without recreating the hardware session.
    pub fn set_bitrate_kbps(&mut self, bitrate_kbps: u32) {
        #[cfg(has_va_roi_enc)]
        unsafe {
            let _ = ffi::kagami_va_set_bitrate(self.raw, bitrate_kbps.clamp(1_000, 100_000) as i32);
        }
        #[cfg(not(has_va_roi_enc))]
        let _ = bitrate_kbps;
    }

    /// Uploads CPU RGBx/BGRA pixels into VA-API VPP (BT.709 GPU CSC) and encodes with up to
    /// 32 hardware ROI bounding boxes (`VAEncMiscParameterTypeROI`).
    pub fn encode_cpu(
        &mut self,
        pixels: &[u8],
        stride: u32,
        is_rgbx: bool,
        rois: &[VaRoiBox],
        force_idr: bool,
    ) -> Result<Option<EncodedVaFrame>> {
        let needed = (stride as usize).saturating_mul(self.height as usize);
        if pixels.len() < needed {
            return Err(anyhow!(
                "pixel buffer too small: {} < {}",
                pixels.len(),
                needed
            ));
        }
        #[cfg(has_va_roi_enc)]
        {
            let mut out_ptr: *mut u8 = std::ptr::null_mut();
            let mut out_len: i32 = 0;
            let mut out_kf: i32 = 0;
            let roi_ptr = if rois.is_empty() {
                std::ptr::null()
            } else {
                rois.as_ptr()
            };
            let rc = unsafe {
                ffi::kagami_va_encode_cpu(
                    self.raw,
                    pixels.as_ptr(),
                    stride as i32,
                    i32::from(is_rgbx),
                    roi_ptr,
                    rois.len().min(32) as i32,
                    i32::from(force_idr),
                    &mut out_ptr,
                    &mut out_len,
                    &mut out_kf,
                )
            };
            if rc < 0 {
                return Err(anyhow!("kagami_va_encode_cpu failed (rc={rc})"));
            }
            if rc == 0 || out_ptr.is_null() || out_len <= 0 {
                return Ok(None);
            }
            let slice = unsafe { std::slice::from_raw_parts(out_ptr, out_len as usize) };
            Ok(Some(EncodedVaFrame {
                data: Bytes::copy_from_slice(slice),
                is_keyframe: out_kf != 0,
            }))
        }
        #[cfg(not(has_va_roi_enc))]
        {
            let _ = (is_rgbx, rois, force_idr);
            Err(anyhow!("built without native libavcodec+libva ROI support"))
        }
    }

    /// Zero-copy encodes a Linux DRM_PRIME_2 DMA-BUF directly from GPU VRAM with hardware ROI.
    #[allow(dead_code)]
    pub fn encode_dmabuf(
        &mut self,
        dma: &VaDmabufDesc,
        rois: &[VaRoiBox],
        force_idr: bool,
    ) -> Result<Option<EncodedVaFrame>> {
        #[cfg(has_va_roi_enc)]
        {
            let mut out_ptr: *mut u8 = std::ptr::null_mut();
            let mut out_len: i32 = 0;
            let mut out_kf: i32 = 0;
            let roi_ptr = if rois.is_empty() {
                std::ptr::null()
            } else {
                rois.as_ptr()
            };
            let rc = unsafe {
                ffi::kagami_va_encode_dmabuf(
                    self.raw,
                    dma as *const VaDmabufDesc,
                    roi_ptr,
                    rois.len().min(32) as i32,
                    i32::from(force_idr),
                    &mut out_ptr,
                    &mut out_len,
                    &mut out_kf,
                )
            };
            if rc < 0 {
                return Err(anyhow!("kagami_va_encode_dmabuf failed (rc={rc})"));
            }
            if rc == 0 || out_ptr.is_null() || out_len <= 0 {
                return Ok(None);
            }
            let slice = unsafe { std::slice::from_raw_parts(out_ptr, out_len as usize) };
            Ok(Some(EncodedVaFrame {
                data: Bytes::copy_from_slice(slice),
                is_keyframe: out_kf != 0,
            }))
        }
        #[cfg(not(has_va_roi_enc))]
        {
            let _ = (dma, rois, force_idr);
            Err(anyhow!("built without native libavcodec+libva ROI support"))
        }
    }
}

impl Drop for VaRoiEncoder {
    fn drop(&mut self) {
        #[cfg(has_va_roi_enc)]
        unsafe {
            if !self.raw.is_null() {
                ffi::kagami_va_destroy(self.raw);
                self.raw = std::ptr::null_mut();
            }
        }
    }
}
