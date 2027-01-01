// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

// Direct libva + libavcodec hardware encoder shim for Kagami:
// - Hardware GPU color-space conversion (RGBx/BGRA -> NV12 BT.709) via VAEntrypointVideoProc
// - Zero-copy DRM_PRIME_2 DMA-BUF import path (for embedded Smithay compositor)
// - Native 32-region VA-API hardware ROI via AV_FRAME_DATA_REGIONS_OF_INTEREST
// - Hardware HEVC, AV1, and H.264 encoding on AMD VCN 4.0 / Intel QSV

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <libavcodec/avcodec.h>
#include <libavutil/frame.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_vaapi.h>
#include <libavutil/opt.h>
#include <libavutil/pixfmt.h>
#include <va/va.h>
#include <va/va_drmcommon.h>
#include <va/va_vpp.h>

typedef struct {
  int32_t left;
  int32_t top;
  int32_t right;
  int32_t bottom;
  int32_t qoffset_num;
  int32_t qoffset_den;
} KagamiRoiBox;

typedef struct {
  int width;
  int height;
  int fps;
  int codec_id;  // 0 = h264, 1 = hevc, 3 = av1
  int bitrate_kbps;
  int64_t pts_counter;

  AVBufferRef *hw_device_ctx;
  AVBufferRef *hw_frames_ctx;
  AVCodecContext *enc_ctx;
  AVFrame *hw_frame;
  AVPacket *pkt;

  VADisplay va_dpy;
  VAConfigID vpp_cfg;
  VAContextID vpp_ctx;
  VASurfaceID rgb_surf;
  uint32_t rgb_fourcc;
} KagamiVaEncoder;

static int create_rgb_surface(KagamiVaEncoder *e, uint32_t fourcc) {
  if (e->rgb_surf != VA_INVALID_SURFACE && e->rgb_fourcc == fourcc) {
    return 0;
  }
  if (e->rgb_surf != VA_INVALID_SURFACE) {
    vaDestroySurfaces(e->va_dpy, &e->rgb_surf, 1);
    e->rgb_surf = VA_INVALID_SURFACE;
  }
  VASurfaceAttrib attrib;
  memset(&attrib, 0, sizeof(attrib));
  attrib.type = VASurfaceAttribPixelFormat;
  attrib.flags = VA_SURFACE_ATTRIB_SETTABLE;
  attrib.value.type = VAGenericValueTypeInteger;
  attrib.value.value.i = (int32_t)fourcc;

  VAStatus st = vaCreateSurfaces(e->va_dpy, VA_RT_FORMAT_RGB32, (unsigned int)e->width,
                                 (unsigned int)e->height, &e->rgb_surf, 1, &attrib, 1);
  if (st != VA_STATUS_SUCCESS) {
    e->rgb_surf = VA_INVALID_SURFACE;
    return -1;
  }
  e->rgb_fourcc = fourcc;
  return 0;
}

static int run_vpp_csc(KagamiVaEncoder *e, VASurfaceID src_surf, VASurfaceID dst_nv12) {
  VAProcPipelineParameterBuffer vpp;
  memset(&vpp, 0, sizeof(vpp));
  VARectangle rect = {0, 0, (uint16_t)e->width, (uint16_t)e->height};
  vpp.surface = src_surf;
  vpp.surface_region = &rect;
  vpp.output_region = &rect;
  vpp.surface_color_standard = VAProcColorStandardSRGB;
  vpp.output_color_standard = VAProcColorStandardBT709;
  vpp.output_background_color = 0xff000000;
  vpp.filter_flags = VA_FILTER_SCALING_FAST;

  VABufferID param_buf = VA_INVALID_ID;
  VAStatus st = vaCreateBuffer(e->va_dpy, e->vpp_ctx, VAProcPipelineParameterBufferType,
                               sizeof(vpp), 1, &vpp, &param_buf);
  if (st != VA_STATUS_SUCCESS) {
    return -1;
  }

  st = vaBeginPicture(e->va_dpy, e->vpp_ctx, dst_nv12);
  if (st != VA_STATUS_SUCCESS) {
    vaDestroyBuffer(e->va_dpy, param_buf);
    return -2;
  }
  st = vaRenderPicture(e->va_dpy, e->vpp_ctx, &param_buf, 1);
  VAStatus end_st = vaEndPicture(e->va_dpy, e->vpp_ctx);
  vaDestroyBuffer(e->va_dpy, param_buf);
  return (st == VA_STATUS_SUCCESS && end_st == VA_STATUS_SUCCESS) ? 0 : -3;
}

static int upload_cpu_to_rgb_surface(KagamiVaEncoder *e, const uint8_t *src, int src_stride,
                                     uint32_t fourcc) {
  if (create_rgb_surface(e, fourcc) != 0) {
    return -1;
  }

  VAImage img;
  memset(&img, 0, sizeof(img));
  int used_derive = 0;
  VAStatus st = vaDeriveImage(e->va_dpy, e->rgb_surf, &img);
  if (st == VA_STATUS_SUCCESS && img.format.fourcc == fourcc) {
    used_derive = 1;
  } else {
    if (st == VA_STATUS_SUCCESS) {
      vaDestroyImage(e->va_dpy, img.image_id);
    }
    VAImageFormat fmt;
    memset(&fmt, 0, sizeof(fmt));
    fmt.fourcc = fourcc;
    fmt.byte_order = VA_LSB_FIRST;
    fmt.bits_per_pixel = 32;
    st = vaCreateImage(e->va_dpy, &fmt, e->width, e->height, &img);
    if (st != VA_STATUS_SUCCESS) {
      return -2;
    }
  }

  void *mapped = NULL;
  st = vaMapBuffer(e->va_dpy, img.buf, &mapped);
  if (st != VA_STATUS_SUCCESS || !mapped) {
    vaDestroyImage(e->va_dpy, img.image_id);
    return -3;
  }

  uint8_t *dst = (uint8_t *)mapped + img.offsets[0];
  int dst_stride = (int)img.pitches[0];
  int row_bytes = e->width * 4;
  if (dst_stride == src_stride && src_stride == row_bytes) {
    memcpy(dst, src, (size_t)row_bytes * (size_t)e->height);
  } else {
    for (int y = 0; y < e->height; ++y) {
      memcpy(dst + (size_t)y * (size_t)dst_stride, src + (size_t)y * (size_t)src_stride,
             (size_t)row_bytes);
    }
  }

  vaUnmapBuffer(e->va_dpy, img.buf);
  if (!used_derive) {
    st = vaPutImage(e->va_dpy, e->rgb_surf, img.image_id, 0, 0, (unsigned int)e->width,
                    (unsigned int)e->height, 0, 0, (unsigned int)e->width,
                    (unsigned int)e->height);
    vaDestroyImage(e->va_dpy, img.image_id);
    if (st != VA_STATUS_SUCCESS) {
      return -4;
    }
  } else {
    vaDestroyImage(e->va_dpy, img.image_id);
  }
  return 0;
}

void kagami_va_destroy(KagamiVaEncoder *e) {
  if (!e) return;
  if (e->pkt) av_packet_free(&e->pkt);
  if (e->hw_frame) av_frame_free(&e->hw_frame);
  if (e->enc_ctx) avcodec_free_context(&e->enc_ctx);
  if (e->va_dpy) {
    if (e->rgb_surf != VA_INVALID_SURFACE) {
      vaDestroySurfaces(e->va_dpy, &e->rgb_surf, 1);
    }
    if (e->vpp_ctx != VA_INVALID_ID) {
      vaDestroyContext(e->va_dpy, e->vpp_ctx);
    }
    if (e->vpp_cfg != VA_INVALID_ID) {
      vaDestroyConfig(e->va_dpy, e->vpp_cfg);
    }
  }
  if (e->hw_frames_ctx) av_buffer_unref(&e->hw_frames_ctx);
  if (e->hw_device_ctx) av_buffer_unref(&e->hw_device_ctx);
  free(e);
}

KagamiVaEncoder *kagami_va_create(const char *drm_device, int width, int height, int fps,
                                  int codec_id, int bitrate_kbps) {
  KagamiVaEncoder *e = (KagamiVaEncoder *)calloc(1, sizeof(KagamiVaEncoder));
  if (!e) return NULL;
  e->width = width;
  e->height = height;
  e->fps = fps > 0 ? fps : 60;
  e->codec_id = codec_id;
  e->bitrate_kbps = bitrate_kbps > 0 ? bitrate_kbps : 24000;
  e->vpp_cfg = VA_INVALID_ID;
  e->vpp_ctx = VA_INVALID_ID;
  e->rgb_surf = VA_INVALID_SURFACE;

  const char *dev = (drm_device && drm_device[0]) ? drm_device : "/dev/dri/renderD128";
  if (av_hwdevice_ctx_create(&e->hw_device_ctx, AV_HWDEVICE_TYPE_VAAPI, dev, NULL, 0) < 0) {
    kagami_va_destroy(e);
    return NULL;
  }

  AVHWDeviceContext *dev_ctx = (AVHWDeviceContext *)e->hw_device_ctx->data;
  AVVAAPIDeviceContext *va_hwctx = (AVVAAPIDeviceContext *)dev_ctx->hwctx;
  e->va_dpy = va_hwctx->display;

  // Create VA-API VPP config + context for GPU hardware RGB->NV12 BT.709 CSC
  if (vaCreateConfig(e->va_dpy, VAProfileNone, VAEntrypointVideoProc, NULL, 0, &e->vpp_cfg) !=
          VA_STATUS_SUCCESS ||
      vaCreateContext(e->va_dpy, e->vpp_cfg, width, height, VA_PROGRESSIVE, NULL, 0, &e->vpp_ctx) !=
          VA_STATUS_SUCCESS) {
    kagami_va_destroy(e);
    return NULL;
  }

  e->hw_frames_ctx = av_hwframe_ctx_alloc(e->hw_device_ctx);
  if (!e->hw_frames_ctx) {
    kagami_va_destroy(e);
    return NULL;
  }
  AVHWFramesContext *frames = (AVHWFramesContext *)e->hw_frames_ctx->data;
  frames->format = AV_PIX_FMT_VAAPI;
  frames->sw_format = AV_PIX_FMT_NV12;
  frames->width = width;
  frames->height = height;
  frames->initial_pool_size = 8;
  if (av_hwframe_ctx_init(e->hw_frames_ctx) < 0) {
    kagami_va_destroy(e);
    return NULL;
  }

  const char *enc_name = "hevc_vaapi";
  if (codec_id == 0) {
    enc_name = "h264_vaapi";
  } else if (codec_id == 3) {
    enc_name = "av1_vaapi";
  }
  const AVCodec *codec = avcodec_find_encoder_by_name(enc_name);
  if (!codec) {
    kagami_va_destroy(e);
    return NULL;
  }

  e->enc_ctx = avcodec_alloc_context3(codec);
  if (!e->enc_ctx) {
    kagami_va_destroy(e);
    return NULL;
  }

  e->enc_ctx->width = width;
  e->enc_ctx->height = height;
  e->enc_ctx->time_base = (AVRational){1, e->fps};
  e->enc_ctx->framerate = (AVRational){e->fps, 1};
  e->enc_ctx->pix_fmt = AV_PIX_FMT_VAAPI;
  e->enc_ctx->hw_frames_ctx = av_buffer_ref(e->hw_frames_ctx);
  e->enc_ctx->bit_rate = (int64_t)e->bitrate_kbps * 1000;
  e->enc_ctx->rc_max_rate = (int64_t)e->bitrate_kbps * 1250;
  e->enc_ctx->rc_buffer_size = (int64_t)e->bitrate_kbps * 500;
  e->enc_ctx->gop_size = e->fps * 4;
  e->enc_ctx->max_b_frames = 0;
  e->enc_ctx->refs = 1;
  e->enc_ctx->color_primaries = AVCOL_PRI_BT709;
  e->enc_ctx->color_trc = AVCOL_TRC_BT709;
  e->enc_ctx->colorspace = AVCOL_SPC_BT709;
  e->enc_ctx->color_range = AVCOL_RANGE_MPEG;

  AVDictionary *opts = NULL;
  av_dict_set(&opts, "rc_mode", "VBR", 0);
  av_dict_set(&opts, "async_depth", "1", 0);
  av_dict_set(&opts, "compression_level", "4", 0);
  if (codec_id == 1) {
    // Emit VPS/SPS/PPS inline on every IDR for instant client attach/recovery
    av_dict_set(&opts, "aud", "0", 0);
  }

  int open_rc = avcodec_open2(e->enc_ctx, codec, &opts);
  av_dict_free(&opts);
  if (open_rc < 0) {
    kagami_va_destroy(e);
    return NULL;
  }

  e->hw_frame = av_frame_alloc();
  e->pkt = av_packet_alloc();
  if (!e->hw_frame || !e->pkt) {
    kagami_va_destroy(e);
    return NULL;
  }
  return e;
}

int kagami_va_set_bitrate(KagamiVaEncoder *e, int bitrate_kbps) {
  if (!e || !e->enc_ctx || bitrate_kbps < 500) return -1;
  e->bitrate_kbps = bitrate_kbps;
  e->enc_ctx->bit_rate = (int64_t)bitrate_kbps * 1000;
  e->enc_ctx->rc_max_rate = (int64_t)bitrate_kbps * 1250;
  e->enc_ctx->rc_buffer_size = (int64_t)bitrate_kbps * 500;
  return 0;
}

static int encode_surface_internal(KagamiVaEncoder *e, VASurfaceID src_rgb_surf,
                                   const KagamiRoiBox *rois, int num_rois, int force_idr,
                                   uint8_t **out_data, int *out_len, int *out_is_keyframe) {
  av_frame_unref(e->hw_frame);
  if (av_hwframe_get_buffer(e->hw_frames_ctx, e->hw_frame, 0) < 0) {
    return -10;
  }

  VASurfaceID dst_nv12 = (VASurfaceID)(uintptr_t)e->hw_frame->data[3];
  if (run_vpp_csc(e, src_rgb_surf, dst_nv12) != 0) {
    return -11;
  }

  e->hw_frame->pts = e->pts_counter++;
  e->hw_frame->pict_type = force_idr ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE;
  if (force_idr) {
    e->hw_frame->flags |= AV_FRAME_FLAG_KEY;
  } else {
    e->hw_frame->flags &= ~AV_FRAME_FLAG_KEY;
  }

  // Attach up to 32 hardware VA-API ROI regions (VAEncMiscParameterTypeROI)!
  if (rois && num_rois > 0) {
    int count = num_rois > 32 ? 32 : num_rois;
    AVFrameSideData *sd = av_frame_new_side_data(
        e->hw_frame, AV_FRAME_DATA_REGIONS_OF_INTEREST, (size_t)count * sizeof(AVRegionOfInterest));
    if (sd) {
      AVRegionOfInterest *dst_roi = (AVRegionOfInterest *)sd->data;
      for (int i = 0; i < count; ++i) {
        dst_roi[i].self_size = sizeof(AVRegionOfInterest);
        dst_roi[i].left = rois[i].left;
        dst_roi[i].top = rois[i].top;
        dst_roi[i].right = rois[i].right;
        dst_roi[i].bottom = rois[i].bottom;
        dst_roi[i].qoffset.num = rois[i].qoffset_num;
        dst_roi[i].qoffset.den = rois[i].qoffset_den > 0 ? rois[i].qoffset_den : 100;
      }
    }
  }

  int rc = avcodec_send_frame(e->enc_ctx, e->hw_frame);
  if (rc < 0) {
    return -12;
  }

  av_packet_unref(e->pkt);
  rc = avcodec_receive_packet(e->enc_ctx, e->pkt);
  if (rc == AVERROR(EAGAIN)) {
    *out_data = NULL;
    *out_len = 0;
    *out_is_keyframe = 0;
    return 0;
  }
  if (rc < 0) {
    return -13;
  }

  *out_data = e->pkt->data;
  *out_len = e->pkt->size;
  *out_is_keyframe = (e->pkt->flags & AV_PKT_FLAG_KEY) ? 1 : 0;
  return 1;
}

int kagami_va_encode_cpu(KagamiVaEncoder *e, const uint8_t *pixels, int stride, int is_rgbx,
                         const KagamiRoiBox *rois, int num_rois, int force_idr, uint8_t **out_data,
                         int *out_len, int *out_is_keyframe) {
  if (!e || !pixels) return -1;
  uint32_t fourcc = is_rgbx ? VA_FOURCC_RGBX : VA_FOURCC_BGRX;
  int up_rc = upload_cpu_to_rgb_surface(e, pixels, stride, fourcc);
  if (up_rc != 0) {
    return up_rc;
  }
  return encode_surface_internal(e, e->rgb_surf, rois, num_rois, force_idr, out_data, out_len,
                                 out_is_keyframe);
}

static uint32_t drm_fourcc_to_va_fourcc(uint32_t drm_fourcc) {
  // DRM_FORMAT_XRGB8888 ('XR24' = 0x34325258) -> VA_FOURCC_BGRX
  // DRM_FORMAT_ARGB8888 ('AR24' = 0x34325241) -> VA_FOURCC_BGRA
  // DRM_FORMAT_XBGR8888 ('XB24' = 0x34324258) -> VA_FOURCC_RGBX
  // DRM_FORMAT_ABGR8888 ('AB24' = 0x34324241) -> VA_FOURCC_RGBA
  switch (drm_fourcc) {
    case 0x34325258u: return VA_FOURCC_BGRX;
    case 0x34325241u: return VA_FOURCC_BGRA;
    case 0x34324258u: return VA_FOURCC_RGBX;
    case 0x34324241u: return VA_FOURCC_RGBA;
    default: return VA_FOURCC_BGRX;
  }
}

typedef struct {
  int32_t fds[4];
  uint32_t offsets[4];
  uint32_t strides[4];
  uint32_t n_planes;
  uint32_t drm_fourcc;
  uint64_t modifier;
} KagamiDmabufDesc;

int kagami_va_encode_dmabuf(KagamiVaEncoder *e, const KagamiDmabufDesc *dma,
                            const KagamiRoiBox *rois, int num_rois, int force_idr,
                            uint8_t **out_data, int *out_len, int *out_is_keyframe) {
  if (!e || !dma || dma->n_planes == 0 || dma->n_planes > 4 || dma->fds[0] < 0) return -1;

  uint32_t va_fourcc = drm_fourcc_to_va_fourcc(dma->drm_fourcc);

  VADRMPRIMESurfaceDescriptor desc;
  memset(&desc, 0, sizeof(desc));
  desc.fourcc = va_fourcc;
  desc.width = (uint32_t)e->width;
  desc.height = (uint32_t)e->height;
  desc.num_objects = dma->n_planes;
  desc.num_layers = 1;
  desc.layers[0].drm_format = dma->drm_fourcc;
  desc.layers[0].num_planes = dma->n_planes;

  for (uint32_t p = 0; p < dma->n_planes; ++p) {
    off_t bo_size = lseek(dma->fds[p], 0, SEEK_END);
    uint32_t min_sz = dma->offsets[p] + dma->strides[p] * (uint32_t)e->height;
    if (bo_size < (off_t)min_sz) bo_size = (off_t)min_sz;
    desc.objects[p].fd = dma->fds[p];
    desc.objects[p].size = (uint32_t)bo_size;
    desc.objects[p].drm_format_modifier = dma->modifier;
    desc.layers[0].object_index[p] = p;
    desc.layers[0].offset[p] = dma->offsets[p];
    desc.layers[0].pitch[p] = dma->strides[p];
  }

  VASurfaceAttrib attribs[2];
  memset(attribs, 0, sizeof(attribs));
  attribs[0].type = VASurfaceAttribMemoryType;
  attribs[0].flags = VA_SURFACE_ATTRIB_SETTABLE;
  attribs[0].value.type = VAGenericValueTypeInteger;
  attribs[0].value.value.i = VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2;

  attribs[1].type = VASurfaceAttribExternalBufferDescriptor;
  attribs[1].flags = VA_SURFACE_ATTRIB_SETTABLE;
  attribs[1].value.type = VAGenericValueTypePointer;
  attribs[1].value.value.p = &desc;

  VASurfaceID prime_surf = VA_INVALID_SURFACE;
  VAStatus st = vaCreateSurfaces(e->va_dpy, VA_RT_FORMAT_RGB32, (unsigned int)e->width,
                                 (unsigned int)e->height, &prime_surf, 1, attribs, 2);
  if (st != VA_STATUS_SUCCESS) {
    fprintf(stderr,
            "[kagami_va] vaCreateSurfaces DRM_PRIME_2 failed: %s (st=%d fourcc=0x%08x planes=%u mod=0x%llx)\n",
            vaErrorStr(st), st, dma->drm_fourcc, dma->n_planes,
            (unsigned long long)dma->modifier);
    return -20;
  }

  int rc = encode_surface_internal(e, prime_surf, rois, num_rois, force_idr, out_data, out_len,
                                   out_is_keyframe);
  vaDestroySurfaces(e->va_dpy, &prime_surf, 1);
  return rc;
}
