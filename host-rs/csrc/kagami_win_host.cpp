// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0
//
// Native Windows C++17 Host Backend Shim for `kagami-host`:
//   1. Dynamic FFmpeg 7.x loader (`avcodec-61.dll`, `avutil-59.dll`, `swscale-8.dll`, `swresample-5.dll`)
//      with hardware encoder cascade: AMD AMF -> NVIDIA NVENC -> Intel QSV -> MediaFoundation -> CPU.
//   2. DXGI Desktop Duplication (`IDXGIOutputDuplication` + D3D11) with automatic access-lost recovery,
//      0 ms Windows hardware cursor shape extraction, and transparent GDI `BitBlt` fallback.
//   3. Win32 kernel input injection (`SendInput`: absolute & raw-relative FPS mouse, wheel, AT Set-1 scancodes).
//   4. WASAPI System Loopback Audio capture (`AUDCLNT_STREAMFLAGS_LOOPBACK`) -> 48 kHz stereo `libopus`.
//   5. Native Win32 UTF-16 <-> UTF-8 Clipboard bridge (`CF_UNICODETEXT`).

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#ifndef WINVER
#define WINVER 0x0A00
#endif

#include <windows.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <avrt.h>
#include <setupapi.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

// ============================================================================
// 1. FFmpeg 7.x Runtime ABI Bridge (verified exact x86_64 LLP64 byte offsets
//    against official FFmpeg 7.1.1 headers: avcodec-61 / avutil-59 / swscale-8 / swresample-5)
// ============================================================================

namespace ff7 {

struct AVRational { int num; int den; };
struct AVChannelLayout {
    int order;
    int nb_channels;
    uint64_t mask;
    void* opaque;
};
struct AVRegionOfInterest {
    uint32_t self_size;
    int top;
    int bottom;
    int left;
    int right;
    AVRational qoffset;
};

constexpr int AV_PIX_FMT_YUV420P = 0;
constexpr int AV_PIX_FMT_NV12 = 23;
constexpr int AV_PIX_FMT_BGRA = 28;
constexpr int AV_PIX_FMT_D3D11 = 171;
constexpr int AV_HWDEVICE_TYPE_D3D11VA = 7;
constexpr int AV_SAMPLE_FMT_S16 = 1;
constexpr int AV_SAMPLE_FMT_FLT = 3;
constexpr int AV_SAMPLE_FMT_FLTP = 8;
constexpr int AV_PICTURE_TYPE_NONE = 0;
constexpr int AV_PICTURE_TYPE_I = 1;
constexpr int AV_PKT_FLAG_KEY = 1;
constexpr int AV_FRAME_FLAG_KEY = 2;
constexpr int AV_CODEC_FLAG_LOW_DELAY = (1 << 19);
constexpr int AV_CODEC_FLAG2_FAST = (1 << 0);
constexpr int AVCOL_PRI_BT709 = 1;
constexpr int AVCOL_TRC_BT709 = 1;
constexpr int AVCOL_SPC_BT709 = 1;
constexpr int AVCOL_RANGE_MPEG = 1;
constexpr int AV_CHANNEL_ORDER_NATIVE = 1;
constexpr uint64_t AV_CH_LAYOUT_STEREO = 0x3ULL;
constexpr int SWS_FAST_BILINEAR = 1;
constexpr int SWS_CS_ITU709 = 1;
constexpr int AV_FRAME_DATA_REGIONS_OF_INTEREST = 18;
constexpr int AVERROR_EAGAIN = -11;

// Exact field accessors (zero LP64/LLP64 divergence; verified against FFmpeg 7.1.1 headers)
template <typename T>
inline T& field(void* base, size_t off) {
    return *reinterpret_cast<T*>(reinterpret_cast<uint8_t*>(base) + off);
}

// AVCodecContext offsets
constexpr size_t CTX_BIT_RATE       = 56;
constexpr size_t CTX_FLAGS          = 64;
constexpr size_t CTX_FLAGS2         = 68;
constexpr size_t CTX_TIME_BASE      = 84;
constexpr size_t CTX_FRAMERATE      = 100;
constexpr size_t CTX_WIDTH          = 116;
constexpr size_t CTX_HEIGHT         = 120;
constexpr size_t CTX_PIX_FMT        = 140;
constexpr size_t CTX_COLOR_PRI      = 148;
constexpr size_t CTX_COLOR_TRC      = 152;
constexpr size_t CTX_COLORSPACE     = 156;
constexpr size_t CTX_COLOR_RANGE    = 160;
constexpr size_t CTX_MAX_B_FRAMES   = 200;
constexpr size_t CTX_GOP_SIZE       = 332;
constexpr size_t CTX_SAMPLE_RATE    = 344;
constexpr size_t CTX_SAMPLE_FMT     = 348;
constexpr size_t CTX_CH_LAYOUT      = 352;
constexpr size_t CTX_FRAME_SIZE     = 376;
constexpr size_t CTX_RC_BUF_SIZE    = 448;
constexpr size_t CTX_RC_MAX_RATE    = 464;
constexpr size_t CTX_HW_FRAMES_CTX  = 552;
constexpr size_t CTX_HW_DEVICE_CTX  = 560;
constexpr size_t CTX_THREAD_COUNT   = 656;

// AVBufferRef / AVHWDeviceContext / AVHWFramesContext offsets (FFmpeg 7.1.1 x64 verified)
constexpr size_t BUFREF_DATA        = 8;
constexpr size_t HWDEV_HWCTX        = 16;
constexpr size_t HWFRM_HWCTX        = 24;
constexpr size_t HWFRM_POOL_SIZE    = 56;
constexpr size_t HWFRM_FORMAT       = 60;
constexpr size_t HWFRM_SW_FORMAT    = 64;
constexpr size_t HWFRM_WIDTH        = 68;
constexpr size_t HWFRM_HEIGHT       = 72;

// AVFrame offsets
constexpr size_t FRM_DATA           = 0;   // uint8_t*[8]
constexpr size_t FRM_LINESIZE       = 64;  // int[8]
constexpr size_t FRM_WIDTH          = 104;
constexpr size_t FRM_HEIGHT         = 108;
constexpr size_t FRM_NB_SAMPLES     = 112;
constexpr size_t FRM_FORMAT         = 116;
constexpr size_t FRM_PICT_TYPE      = 124;
constexpr size_t FRM_PTS            = 136;
constexpr size_t FRM_SAMPLE_RATE    = 192;
constexpr size_t FRM_FLAGS          = 292;
constexpr size_t FRM_COLOR_RANGE    = 296;
constexpr size_t FRM_COLOR_PRI      = 300;
constexpr size_t FRM_COLOR_TRC      = 304;
constexpr size_t FRM_COLORSPACE     = 308;
constexpr size_t FRM_CH_LAYOUT      = 408;

// AVPacket offsets
constexpr size_t PKT_PTS            = 8;
constexpr size_t PKT_DATA           = 24;
constexpr size_t PKT_SIZE           = 32;
constexpr size_t PKT_FLAGS          = 40;

// AVFrameSideData.data offset
constexpr size_t SD_DATA            = 8;

struct Api {
    bool loaded = false;
    bool attempted = false;
    std::string dll_dir;

    void* (*avcodec_find_encoder_by_name)(const char*) = nullptr;
    void* (*avcodec_alloc_context3)(const void*) = nullptr;
    int   (*avcodec_open2)(void*, const void*, void**) = nullptr;
    void  (*avcodec_free_context)(void**) = nullptr;
    int   (*avcodec_send_frame)(void*, const void*) = nullptr;
    int   (*avcodec_receive_packet)(void*, void*) = nullptr;
    void* (*av_packet_alloc)(void) = nullptr;
    void  (*av_packet_free)(void**) = nullptr;
    void  (*av_packet_unref)(void*) = nullptr;

    void* (*av_frame_alloc)(void) = nullptr;
    void  (*av_frame_free)(void**) = nullptr;
    int   (*av_frame_get_buffer)(void*, int) = nullptr;
    int   (*av_frame_make_writable)(void*) = nullptr;
    void* (*av_frame_new_side_data)(void*, int, size_t) = nullptr;
    void  (*av_frame_remove_side_data)(void*, int) = nullptr;
    int   (*av_dict_set)(void**, const char*, const char*, int) = nullptr;
    void  (*av_dict_free)(void**) = nullptr;
    void  (*av_log_set_level)(int) = nullptr;
    void* (*av_buffer_ref)(void*) = nullptr;
    void  (*av_buffer_unref)(void**) = nullptr;
    void* (*av_hwdevice_ctx_alloc)(int) = nullptr;
    int   (*av_hwdevice_ctx_init)(void*) = nullptr;
    void* (*av_hwframe_ctx_alloc)(void*) = nullptr;
    int   (*av_hwframe_ctx_init)(void*) = nullptr;
    int   (*av_hwframe_get_buffer)(void*, void*, int) = nullptr;
    void  (*av_frame_unref)(void*) = nullptr;

    void* (*sws_getContext)(int, int, int, int, int, int, int, void*, void*, const double*) = nullptr;
    void  (*sws_freeContext)(void*) = nullptr;
    int   (*sws_scale)(void*, const uint8_t* const*, const int*, int, int, uint8_t* const*, const int*) = nullptr;
    const int* (*sws_getCoefficients)(int) = nullptr;
    int   (*sws_setColorspaceDetails)(void*, const int[4], int, const int[4], int, int, int, int) = nullptr;

    int   (*swr_alloc_set_opts2)(void**, const AVChannelLayout*, int, int,
                                 const AVChannelLayout*, int, int, int, void*) = nullptr;
    int   (*swr_init)(void*) = nullptr;
    void  (*swr_free)(void**) = nullptr;
    int   (*swr_convert)(void*, uint8_t**, int, const uint8_t**, int) = nullptr;
};

static Api g_api;
static INIT_ONCE g_api_once = INIT_ONCE_STATIC_INIT;

static bool dir_has_avcodec(const std::string& dir) {
    if (dir.empty()) return false;
    std::string p = dir + "\\avcodec-61.dll";
    DWORD attr = GetFileAttributesA(p.c_str());
    return attr != INVALID_FILE_ATTRIBUTES && !(attr & FILE_ATTRIBUTE_DIRECTORY);
}

static std::string find_ffmpeg_dir() {
    std::vector<std::string> candidates;

    // 1. Directory of kagami-host.exe
    char exe_path[MAX_PATH] = {};
    if (GetModuleFileNameA(nullptr, exe_path, MAX_PATH) > 0) {
        std::string s(exe_path);
        auto pos = s.find_last_of("\\/");
        if (pos != std::string::npos) {
            candidates.push_back(s.substr(0, pos));
            candidates.push_back(s.substr(0, pos) + "\\ffmpeg");
        }
    }

    // 2. %LOCALAPPDATA%\Kagami and WinGet Gyan.FFmpeg.Shared cache
    char local_app[MAX_PATH] = {};
    if (GetEnvironmentVariableA("LOCALAPPDATA", local_app, MAX_PATH) > 0) {
        std::string la(local_app);
        candidates.push_back(la + "\\Kagami");

        std::string wg_base = la + "\\Microsoft\\WinGet\\Packages\\Gyan.FFmpeg.Shared*";
        WIN32_FIND_DATAA fd1 = {};
        HANDLE h1 = FindFirstFileA(wg_base.c_str(), &fd1);
        if (h1 != INVALID_HANDLE_VALUE) {
            do {
                if (fd1.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
                    std::string pkg_dir = la + "\\Microsoft\\WinGet\\Packages\\" + fd1.cFileName;
                    candidates.push_back(pkg_dir + "\\bin");
                    WIN32_FIND_DATAA fd2 = {};
                    HANDLE h2 = FindFirstFileA((pkg_dir + "\\ffmpeg*").c_str(), &fd2);
                    if (h2 != INVALID_HANDLE_VALUE) {
                        do {
                            if (fd2.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
                                candidates.push_back(pkg_dir + "\\" + fd2.cFileName + "\\bin");
                            }
                        } while (FindNextFileA(h2, &fd2));
                        FindClose(h2);
                    }
                }
            } while (FindNextFileA(h1, &fd1));
            FindClose(h1);
        }
    }

    candidates.push_back("C:\\ffmpeg\\bin");

    for (const auto& dir : candidates) {
        if (dir_has_avcodec(dir)) return dir;
    }
    return "";
}

template <typename Fn>
static bool load_sym(HMODULE mod, const char* name, Fn& out) {
    out = reinterpret_cast<Fn>(reinterpret_cast<void*>(GetProcAddress(mod, name)));
    return out != nullptr;
}

static BOOL CALLBACK load_ff7_once(PINIT_ONCE, PVOID, PVOID*) {
    g_api.attempted = true;

    std::string dir = find_ffmpeg_dir();
    if (!dir.empty()) {
        SetDllDirectoryA(dir.c_str());
        g_api.dll_dir = dir;
    }

    HMODULE h_util = LoadLibraryA("avutil-59.dll");
    HMODULE h_codec = LoadLibraryA("avcodec-61.dll");
    HMODULE h_sws = LoadLibraryA("swscale-8.dll");
    HMODULE h_swr = LoadLibraryA("swresample-5.dll");
    if (!h_util || !h_codec || !h_sws) {
        return TRUE;
    }

    bool ok = true;
    ok &= load_sym(h_codec, "avcodec_find_encoder_by_name", g_api.avcodec_find_encoder_by_name);
    ok &= load_sym(h_codec, "avcodec_alloc_context3", g_api.avcodec_alloc_context3);
    ok &= load_sym(h_codec, "avcodec_open2", g_api.avcodec_open2);
    ok &= load_sym(h_codec, "avcodec_free_context", g_api.avcodec_free_context);
    ok &= load_sym(h_codec, "avcodec_send_frame", g_api.avcodec_send_frame);
    ok &= load_sym(h_codec, "avcodec_receive_packet", g_api.avcodec_receive_packet);
    ok &= load_sym(h_codec, "av_packet_alloc", g_api.av_packet_alloc);
    ok &= load_sym(h_codec, "av_packet_free", g_api.av_packet_free);
    ok &= load_sym(h_codec, "av_packet_unref", g_api.av_packet_unref);

    ok &= load_sym(h_util, "av_frame_alloc", g_api.av_frame_alloc);
    ok &= load_sym(h_util, "av_frame_free", g_api.av_frame_free);
    ok &= load_sym(h_util, "av_frame_get_buffer", g_api.av_frame_get_buffer);
    ok &= load_sym(h_util, "av_frame_make_writable", g_api.av_frame_make_writable);
    ok &= load_sym(h_util, "av_frame_new_side_data", g_api.av_frame_new_side_data);
    ok &= load_sym(h_util, "av_frame_remove_side_data", g_api.av_frame_remove_side_data);
    ok &= load_sym(h_util, "av_dict_set", g_api.av_dict_set);
    ok &= load_sym(h_util, "av_dict_free", g_api.av_dict_free);
    load_sym(h_util, "av_log_set_level", g_api.av_log_set_level);
    load_sym(h_util, "av_buffer_ref", g_api.av_buffer_ref);
    load_sym(h_util, "av_buffer_unref", g_api.av_buffer_unref);
    load_sym(h_util, "av_hwdevice_ctx_alloc", g_api.av_hwdevice_ctx_alloc);
    load_sym(h_util, "av_hwdevice_ctx_init", g_api.av_hwdevice_ctx_init);
    load_sym(h_util, "av_hwframe_ctx_alloc", g_api.av_hwframe_ctx_alloc);
    load_sym(h_util, "av_hwframe_ctx_init", g_api.av_hwframe_ctx_init);
    load_sym(h_util, "av_hwframe_get_buffer", g_api.av_hwframe_get_buffer);
    load_sym(h_util, "av_frame_unref", g_api.av_frame_unref);

    ok &= load_sym(h_sws, "sws_getContext", g_api.sws_getContext);
    ok &= load_sym(h_sws, "sws_freeContext", g_api.sws_freeContext);
    ok &= load_sym(h_sws, "sws_scale", g_api.sws_scale);
    load_sym(h_sws, "sws_getCoefficients", g_api.sws_getCoefficients);
    load_sym(h_sws, "sws_setColorspaceDetails", g_api.sws_setColorspaceDetails);

    if (h_swr) {
        load_sym(h_swr, "swr_alloc_set_opts2", g_api.swr_alloc_set_opts2);
        load_sym(h_swr, "swr_init", g_api.swr_init);
        load_sym(h_swr, "swr_free", g_api.swr_free);
        load_sym(h_swr, "swr_convert", g_api.swr_convert);
    }

    if (ok && g_api.av_log_set_level) {
        g_api.av_log_set_level(16); // AV_LOG_ERROR
    }
    g_api.loaded = ok;
    return TRUE;
}

static bool ensure_loaded() {
    InitOnceExecuteOnce(&g_api_once, load_ff7_once, nullptr, nullptr);
    return g_api.loaded;
}

} // namespace ff7

// ============================================================================
// 2. Video Hardware Encoder (AMD AMF -> NVENC -> QSV -> MF -> CPU fallback)
// ============================================================================

struct KagamiWinRoiBox {
    int32_t left;
    int32_t top;
    int32_t right;
    int32_t bottom;
    int32_t qoffset_num;
    int32_t qoffset_den;
};

struct KagamiWinEncoder {
    void* ctx = nullptr;
    void* frame = nullptr;
    void* pkt = nullptr;
    void* sws = nullptr;
    int width = 0;
    int height = 0;
    int pix_fmt = ff7::AV_PIX_FMT_NV12;
    int64_t pts = 0;
    std::string name;
};

static const std::vector<std::pair<const char*, int>>& encoder_candidates(int codec_id) {
    static const std::vector<std::pair<const char*, int>> kH264 = {
        {"h264_amf", ff7::AV_PIX_FMT_NV12},
        {"h264_nvenc", ff7::AV_PIX_FMT_NV12},
        {"h264_qsv", ff7::AV_PIX_FMT_NV12},
        {"h264_mf", ff7::AV_PIX_FMT_NV12},
        {"libx264", ff7::AV_PIX_FMT_YUV420P},
    };
    static const std::vector<std::pair<const char*, int>> kHevc = {
        {"hevc_amf", ff7::AV_PIX_FMT_NV12},
        {"hevc_nvenc", ff7::AV_PIX_FMT_NV12},
        {"hevc_qsv", ff7::AV_PIX_FMT_NV12},
        {"hevc_mf", ff7::AV_PIX_FMT_NV12},
        {"libx265", ff7::AV_PIX_FMT_YUV420P},
    };
    static const std::vector<std::pair<const char*, int>> kAv1 = {
        {"av1_amf", ff7::AV_PIX_FMT_NV12},
        {"av1_nvenc", ff7::AV_PIX_FMT_NV12},
        {"av1_qsv", ff7::AV_PIX_FMT_NV12},
        {"libsvtav1", ff7::AV_PIX_FMT_YUV420P},
    };
    if (codec_id == 0) return kH264;
    if (codec_id == 2) return kAv1;
    return kHevc;
}

static void* try_open_encoder(const char* enc_name, int pix_fmt, int w, int h, int fps, int bitrate_kbps) {
    void* codec = ff7::g_api.avcodec_find_encoder_by_name(enc_name);
    if (!codec) return nullptr;

    void* ctx = ff7::g_api.avcodec_alloc_context3(codec);
    if (!ctx) return nullptr;

    int64_t bps = static_cast<int64_t>(std::max(bitrate_kbps, 500)) * 1000LL;
    ff7::field<int>(ctx, ff7::CTX_WIDTH) = w;
    ff7::field<int>(ctx, ff7::CTX_HEIGHT) = h;
    ff7::field<int>(ctx, ff7::CTX_PIX_FMT) = pix_fmt;
    ff7::field<ff7::AVRational>(ctx, ff7::CTX_TIME_BASE) = {1, std::max(fps, 15)};
    ff7::field<ff7::AVRational>(ctx, ff7::CTX_FRAMERATE) = {std::max(fps, 15), 1};
    ff7::field<int64_t>(ctx, ff7::CTX_BIT_RATE) = bps;
    ff7::field<int64_t>(ctx, ff7::CTX_RC_MAX_RATE) = bps;
    ff7::field<int>(ctx, ff7::CTX_RC_BUF_SIZE) = static_cast<int>(std::min<int64_t>(bps / 2, 16 * 1024 * 1024));
    ff7::field<int>(ctx, ff7::CTX_GOP_SIZE) = std::max(fps * 2, 60);
    ff7::field<int>(ctx, ff7::CTX_MAX_B_FRAMES) = 0;
    ff7::field<int>(ctx, ff7::CTX_FLAGS) |= ff7::AV_CODEC_FLAG_LOW_DELAY;
    ff7::field<int>(ctx, ff7::CTX_FLAGS2) |= ff7::AV_CODEC_FLAG2_FAST;
    ff7::field<int>(ctx, ff7::CTX_COLOR_PRI) = ff7::AVCOL_PRI_BT709;
    ff7::field<int>(ctx, ff7::CTX_COLOR_TRC) = ff7::AVCOL_TRC_BT709;
    ff7::field<int>(ctx, ff7::CTX_COLORSPACE) = ff7::AVCOL_SPC_BT709;
    ff7::field<int>(ctx, ff7::CTX_COLOR_RANGE) = ff7::AVCOL_RANGE_MPEG;
    ff7::field<int>(ctx, ff7::CTX_THREAD_COUNT) = 4;

    void* opts = nullptr;
    std::string ename(enc_name);
    if (ename.find("_amf") != std::string::npos) {
        ff7::g_api.av_dict_set(&opts, "usage", "ultralowlatency", 0);
        ff7::g_api.av_dict_set(&opts, "quality", "speed", 0);
        ff7::g_api.av_dict_set(&opts, "latency", "1", 0);
        ff7::g_api.av_dict_set(&opts, "rc", "cbr", 0);
        ff7::g_api.av_dict_set(&opts, "header_insertion_mode", "idr", 0);
        ff7::g_api.av_dict_set(&opts, "preanalysis", "0", 0);
    } else if (ename.find("_nvenc") != std::string::npos) {
        ff7::g_api.av_dict_set(&opts, "preset", "p1", 0);
        ff7::g_api.av_dict_set(&opts, "tune", "ull", 0);
        ff7::g_api.av_dict_set(&opts, "zerolatency", "1", 0);
        ff7::g_api.av_dict_set(&opts, "rc", "cbr", 0);
        ff7::g_api.av_dict_set(&opts, "repeat_headers", "1", 0);
    } else if (ename.find("_qsv") != std::string::npos) {
        ff7::g_api.av_dict_set(&opts, "preset", "veryfast", 0);
        ff7::g_api.av_dict_set(&opts, "async_depth", "1", 0);
    } else if (ename.find("_mf") != std::string::npos) {
        ff7::g_api.av_dict_set(&opts, "rate_control", "cbr", 0);
        ff7::g_api.av_dict_set(&opts, "scenario", "live_streaming", 0);
    } else if (ename == "libx264") {
        ff7::g_api.av_dict_set(&opts, "preset", "ultrafast", 0);
        ff7::g_api.av_dict_set(&opts, "tune", "zerolatency", 0);
    } else if (ename == "libx265") {
        ff7::g_api.av_dict_set(&opts, "preset", "ultrafast", 0);
        ff7::g_api.av_dict_set(&opts, "tune", "zerolatency", 0);
        ff7::g_api.av_dict_set(&opts, "x265-params", "repeat-headers=1:bframes=0:log-level=error", 0);
    } else if (ename == "libsvtav1") {
        // SVT-AV1 2.x rejects VBV maxrate/bufsize unless rc=2; keep clean low-latency VBR/CBR config
        ff7::field<int64_t>(ctx, ff7::CTX_RC_MAX_RATE) = 0;
        ff7::field<int>(ctx, ff7::CTX_RC_BUF_SIZE) = 0;
        ff7::g_api.av_dict_set(&opts, "preset", "12", 0);
        ff7::g_api.av_dict_set(&opts, "svtav1-params", "pred-struct=1:rc=1", 0);
    }

    int rc = ff7::g_api.avcodec_open2(ctx, codec, &opts);
    ff7::g_api.av_dict_free(&opts);
    if (rc < 0 && ename == "libsvtav1") {
        // Safe fallback: minimal SVT-AV1 preset without extra params
        ff7::g_api.avcodec_free_context(&ctx);
        ctx = ff7::g_api.avcodec_alloc_context3(codec);
        if (!ctx) return nullptr;
        ff7::field<int>(ctx, ff7::CTX_WIDTH) = w;
        ff7::field<int>(ctx, ff7::CTX_HEIGHT) = h;
        ff7::field<int>(ctx, ff7::CTX_PIX_FMT) = pix_fmt;
        ff7::field<ff7::AVRational>(ctx, ff7::CTX_TIME_BASE) = {1, std::max(fps, 15)};
        ff7::field<ff7::AVRational>(ctx, ff7::CTX_FRAMERATE) = {std::max(fps, 15), 1};
        ff7::field<int64_t>(ctx, ff7::CTX_BIT_RATE) = bps;
        ff7::field<int>(ctx, ff7::CTX_GOP_SIZE) = std::max(fps * 2, 60);
        ff7::field<int>(ctx, ff7::CTX_MAX_B_FRAMES) = 0;
        ff7::g_api.av_dict_set(&opts, "preset", "12", 0);
        rc = ff7::g_api.avcodec_open2(ctx, codec, &opts);
        ff7::g_api.av_dict_free(&opts);
    }
    if (rc < 0) {
        ff7::g_api.avcodec_free_context(&ctx);
        return nullptr;
    }
    return ctx;
}

extern "C" {

void kagami_win_free_buf(uint8_t* p) {
    if (p) std::free(p);
}

int kagami_win_enc_probe(int codec_id, char* out_name, int out_cap) {
    if (!ff7::ensure_loaded()) {
        if (out_name && out_cap > 0) std::snprintf(out_name, out_cap, "missing-ffmpeg7");
        return -1;
    }
    for (const auto& [name, pix_fmt] : encoder_candidates(codec_id)) {
        void* ctx = try_open_encoder(name, pix_fmt, 640, 360, 60, 6000);
        if (ctx) {
            ff7::g_api.avcodec_free_context(&ctx);
            if (out_name && out_cap > 0) std::snprintf(out_name, out_cap, "%s", name);
            return 0;
        }
    }
    if (out_name && out_cap > 0) std::snprintf(out_name, out_cap, "none");
    return -2;
}

KagamiWinEncoder* kagami_win_enc_create(
    int width,
    int height,
    int fps,
    int codec_id,
    int bitrate_kbps,
    char* out_name,
    int out_cap)
{
    if (!ff7::ensure_loaded()) return nullptr;
    int w = std::max(width & ~1, 64);
    int h = std::max(height & ~1, 64);

    for (const auto& [name, pix_fmt] : encoder_candidates(codec_id)) {
        void* ctx = try_open_encoder(name, pix_fmt, w, h, fps, bitrate_kbps);
        if (!ctx) continue;

        void* frame = ff7::g_api.av_frame_alloc();
        void* pkt = ff7::g_api.av_packet_alloc();
        void* sws = ff7::g_api.sws_getContext(
            w, h, ff7::AV_PIX_FMT_BGRA,
            w, h, pix_fmt,
            ff7::SWS_FAST_BILINEAR, nullptr, nullptr, nullptr);

        if (!frame || !pkt || !sws) {
            if (sws) ff7::g_api.sws_freeContext(sws);
            if (frame) ff7::g_api.av_frame_free(&frame);
            if (pkt) ff7::g_api.av_packet_free(&pkt);
            ff7::g_api.avcodec_free_context(&ctx);
            return nullptr;
        }

        if (ff7::g_api.sws_getCoefficients && ff7::g_api.sws_setColorspaceDetails) {
            const int* coef = ff7::g_api.sws_getCoefficients(ff7::SWS_CS_ITU709);
            if (coef) {
                ff7::g_api.sws_setColorspaceDetails(sws, coef, 1, coef, 0, 0, 1 << 16, 1 << 16);
            }
        }

        ff7::field<int>(frame, ff7::FRM_WIDTH) = w;
        ff7::field<int>(frame, ff7::FRM_HEIGHT) = h;
        ff7::field<int>(frame, ff7::FRM_FORMAT) = pix_fmt;
        ff7::field<int>(frame, ff7::FRM_COLOR_PRI) = ff7::AVCOL_PRI_BT709;
        ff7::field<int>(frame, ff7::FRM_COLOR_TRC) = ff7::AVCOL_TRC_BT709;
        ff7::field<int>(frame, ff7::FRM_COLORSPACE) = ff7::AVCOL_SPC_BT709;
        ff7::field<int>(frame, ff7::FRM_COLOR_RANGE) = ff7::AVCOL_RANGE_MPEG;

        if (ff7::g_api.av_frame_get_buffer(frame, 32) < 0) {
            ff7::g_api.sws_freeContext(sws);
            ff7::g_api.av_frame_free(&frame);
            ff7::g_api.av_packet_free(&pkt);
            ff7::g_api.avcodec_free_context(&ctx);
            return nullptr;
        }

        auto* enc = new KagamiWinEncoder();
        enc->ctx = ctx;
        enc->frame = frame;
        enc->pkt = pkt;
        enc->sws = sws;
        enc->width = w;
        enc->height = h;
        enc->pix_fmt = pix_fmt;
        enc->name = name;
        if (out_name && out_cap > 0) std::snprintf(out_name, out_cap, "%s", name);
        return enc;
    }
    return nullptr;
}

void kagami_win_enc_set_bitrate(KagamiWinEncoder* enc, int bitrate_kbps) {
    if (!enc || !enc->ctx) return;
    int64_t bps = static_cast<int64_t>(std::max(bitrate_kbps, 500)) * 1000LL;
    ff7::field<int64_t>(enc->ctx, ff7::CTX_BIT_RATE) = bps;
    ff7::field<int64_t>(enc->ctx, ff7::CTX_RC_MAX_RATE) = bps;
    ff7::field<int>(enc->ctx, ff7::CTX_RC_BUF_SIZE) = static_cast<int>(std::min<int64_t>(bps / 2, 16 * 1024 * 1024));
}

int kagami_win_enc_encode(
    KagamiWinEncoder* enc,
    const uint8_t* bgra,
    int stride,
    const KagamiWinRoiBox* rois,
    int num_rois,
    int force_idr,
    uint8_t** out_data,
    int* out_len,
    int* out_is_keyframe)
{
    if (!enc || !bgra || !out_data || !out_len || !out_is_keyframe) return -1;
    *out_data = nullptr;
    *out_len = 0;
    *out_is_keyframe = 0;

    if (ff7::g_api.av_frame_make_writable(enc->frame) < 0) return -2;

    const uint8_t* src_slices[4] = {bgra, nullptr, nullptr, nullptr};
    int src_strides[4] = {stride, 0, 0, 0};
    auto** dst_data = &ff7::field<uint8_t*>(enc->frame, ff7::FRM_DATA);
    auto* dst_linesize = &ff7::field<int>(enc->frame, ff7::FRM_LINESIZE);

    ff7::g_api.sws_scale(enc->sws, src_slices, src_strides, 0, enc->height, dst_data, dst_linesize);

    ff7::g_api.av_frame_remove_side_data(enc->frame, ff7::AV_FRAME_DATA_REGIONS_OF_INTEREST);
    if (rois && num_rois > 0) {
        int n = std::min(num_rois, 32);
        void* sd = ff7::g_api.av_frame_new_side_data(
            enc->frame,
            ff7::AV_FRAME_DATA_REGIONS_OF_INTEREST,
            static_cast<size_t>(n) * sizeof(ff7::AVRegionOfInterest));
        if (sd) {
            auto* dst = reinterpret_cast<ff7::AVRegionOfInterest*>(ff7::field<uint8_t*>(sd, ff7::SD_DATA));
            for (int i = 0; i < n; ++i) {
                dst[i].self_size = sizeof(ff7::AVRegionOfInterest);
                dst[i].left = rois[i].left;
                dst[i].top = rois[i].top;
                dst[i].right = rois[i].right;
                dst[i].bottom = rois[i].bottom;
                dst[i].qoffset.num = rois[i].qoffset_num;
                dst[i].qoffset.den = std::max(rois[i].qoffset_den, 1);
            }
        }
    }

    ff7::field<int64_t>(enc->frame, ff7::FRM_PTS) = enc->pts++;
    if (force_idr) {
        ff7::field<int>(enc->frame, ff7::FRM_PICT_TYPE) = ff7::AV_PICTURE_TYPE_I;
        ff7::field<int>(enc->frame, ff7::FRM_FLAGS) |= ff7::AV_FRAME_FLAG_KEY;
    } else {
        ff7::field<int>(enc->frame, ff7::FRM_PICT_TYPE) = ff7::AV_PICTURE_TYPE_NONE;
        ff7::field<int>(enc->frame, ff7::FRM_FLAGS) &= ~ff7::AV_FRAME_FLAG_KEY;
    }

    if (ff7::g_api.avcodec_send_frame(enc->ctx, enc->frame) < 0) return -3;

    ff7::g_api.av_packet_unref(enc->pkt);
    int rc = ff7::g_api.avcodec_receive_packet(enc->ctx, enc->pkt);
    if (rc == ff7::AVERROR_EAGAIN) return 1; // encoder warming up
    if (rc < 0) return -4;

    int pkt_sz = ff7::field<int>(enc->pkt, ff7::PKT_SIZE);
    uint8_t* pkt_data = ff7::field<uint8_t*>(enc->pkt, ff7::PKT_DATA);
    int pkt_flags = ff7::field<int>(enc->pkt, ff7::PKT_FLAGS);

    if (pkt_sz <= 0 || !pkt_data) {
        ff7::g_api.av_packet_unref(enc->pkt);
        return 1;
    }

    auto* copy = static_cast<uint8_t*>(std::malloc(static_cast<size_t>(pkt_sz)));
    if (!copy) {
        ff7::g_api.av_packet_unref(enc->pkt);
        return -5;
    }
    std::memcpy(copy, pkt_data, static_cast<size_t>(pkt_sz));
    *out_data = copy;
    *out_len = pkt_sz;
    *out_is_keyframe = (pkt_flags & ff7::AV_PKT_FLAG_KEY) ? 1 : 0;
    ff7::g_api.av_packet_unref(enc->pkt);
    return 0;
}

void kagami_win_enc_destroy(KagamiWinEncoder* enc) {
    if (!enc) return;
    if (enc->sws) ff7::g_api.sws_freeContext(enc->sws);
    if (enc->frame) ff7::g_api.av_frame_free(&enc->frame);
    if (enc->pkt) ff7::g_api.av_packet_free(&enc->pkt);
    if (enc->ctx) ff7::g_api.avcodec_free_context(&enc->ctx);
    delete enc;
}

} // extern "C"

struct KagamiWinRect {
    int32_t x;
    int32_t y;
    int32_t w;
    int32_t h;
};

// Zero-Copy D3D11 VideoProcessor (BGRA -> NV12 BT.709 in VRAM) + AV_PIX_FMT_D3D11 Hardware Encoder
struct KagamiWinGpuEncoder {
    ID3D11Device* dev = nullptr;
    ID3D11DeviceContext* ctx = nullptr;
    ID3D11VideoDevice* vdev = nullptr;
    ID3D11VideoContext* vctx = nullptr;
    ID3D11VideoProcessorEnumerator* vpenum = nullptr;
    ID3D11VideoProcessor* vproc = nullptr;

    void* hw_dev_ctx = nullptr;
    void* hw_frames_ctx = nullptr;
    void* av_ctx = nullptr;
    void* av_frame = nullptr;
    void* av_pkt = nullptr;
    int width = 0;
    int height = 0;
    int64_t pts = 0;
    std::string name;
};

static const std::vector<const char*>& d3d11_gpu_encoder_candidates(int codec_id) {
    static const std::vector<const char*> kH264 = {"h264_amf", "h264_nvenc", "h264_qsv"};
    static const std::vector<const char*> kHevc = {"hevc_amf", "hevc_nvenc", "hevc_qsv"};
    static const std::vector<const char*> kAv1  = {"av1_amf",  "av1_nvenc",  "av1_qsv"};
    if (codec_id == 0) return kH264;
    if (codec_id == 2) return kAv1;
    return kHevc;
}

static KagamiWinGpuEncoder* create_gpu_d3d11_encoder(
    ID3D11Device* dev,
    ID3D11DeviceContext* ctx,
    int width,
    int height,
    int fps,
    int codec_id,
    int bitrate_kbps,
    char* out_name,
    int out_cap)
{
    if (!dev || !ctx || !ff7::ensure_loaded()
        || !ff7::g_api.av_hwdevice_ctx_alloc || !ff7::g_api.av_hwframe_ctx_alloc
        || !ff7::g_api.av_hwframe_get_buffer || !ff7::g_api.av_frame_unref)
    {
        return nullptr;
    }

    int w = std::max(width & ~1, 64);
    int h = std::max(height & ~1, 64);

    ID3D10Multithread* mt = nullptr;
    if (SUCCEEDED(dev->QueryInterface(__uuidof(ID3D10Multithread), reinterpret_cast<void**>(&mt))) && mt) {
        mt->SetMultithreadProtected(TRUE);
        mt->Release();
    }

    ID3D11VideoDevice* vdev = nullptr;
    ID3D11VideoContext* vctx = nullptr;
    if (FAILED(dev->QueryInterface(__uuidof(ID3D11VideoDevice), reinterpret_cast<void**>(&vdev)))
        || FAILED(ctx->QueryInterface(__uuidof(ID3D11VideoContext), reinterpret_cast<void**>(&vctx))))
    {
        if (vctx) vctx->Release();
        if (vdev) vdev->Release();
        return nullptr;
    }

    D3D11_VIDEO_PROCESSOR_CONTENT_DESC cdesc = {};
    cdesc.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
    cdesc.InputFrameRate.Numerator = static_cast<UINT>(std::max(fps, 15));
    cdesc.InputFrameRate.Denominator = 1;
    cdesc.InputWidth = static_cast<UINT>(w);
    cdesc.InputHeight = static_cast<UINT>(h);
    cdesc.OutputFrameRate.Numerator = static_cast<UINT>(std::max(fps, 15));
    cdesc.OutputFrameRate.Denominator = 1;
    cdesc.OutputWidth = static_cast<UINT>(w);
    cdesc.OutputHeight = static_cast<UINT>(h);
    cdesc.Usage = D3D11_VIDEO_USAGE_PLAYBACK_NORMAL;

    ID3D11VideoProcessorEnumerator* vpenum = nullptr;
    ID3D11VideoProcessor* vproc = nullptr;
    if (FAILED(vdev->CreateVideoProcessorEnumerator(&cdesc, &vpenum))
        || FAILED(vdev->CreateVideoProcessor(vpenum, 0, &vproc)))
    {
        if (vproc) vproc->Release();
        if (vpenum) vpenum->Release();
        vctx->Release();
        vdev->Release();
        return nullptr;
    }

    // Configure exact BT.709 RGB Full -> YCbCr BT.709 Studio Range in hardware GPU VideoProcessor
    D3D11_VIDEO_PROCESSOR_COLOR_SPACE in_cs = {};
    in_cs.Usage = 0;
    in_cs.RGB_Range = 0; // Full 0..255
    in_cs.YCbCr_Matrix = 1; // BT.709
    in_cs.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_0_255;
    vctx->VideoProcessorSetStreamColorSpace(vproc, 0, &in_cs);

    D3D11_VIDEO_PROCESSOR_COLOR_SPACE out_cs = {};
    out_cs.Usage = 0;
    out_cs.RGB_Range = 1;
    out_cs.YCbCr_Matrix = 1; // BT.709
    out_cs.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_16_235;
    vctx->VideoProcessorSetOutputColorSpace(vproc, &out_cs);

    void* hw_dev = ff7::g_api.av_hwdevice_ctx_alloc(ff7::AV_HWDEVICE_TYPE_D3D11VA);
    if (!hw_dev) {
        vproc->Release(); vpenum->Release(); vctx->Release(); vdev->Release();
        return nullptr;
    }
    void* hw_dev_data = ff7::field<void*>(hw_dev, ff7::BUFREF_DATA);
    void* hw_dev_hwctx = ff7::field<void*>(hw_dev_data, ff7::HWDEV_HWCTX);
    dev->AddRef();
    *reinterpret_cast<ID3D11Device**>(hw_dev_hwctx) = dev;
    if (ff7::g_api.av_hwdevice_ctx_init(hw_dev) < 0) {
        ff7::g_api.av_buffer_unref(&hw_dev);
        vproc->Release(); vpenum->Release(); vctx->Release(); vdev->Release();
        return nullptr;
    }

    void* hw_frames = ff7::g_api.av_hwframe_ctx_alloc(hw_dev);
    if (!hw_frames) {
        ff7::g_api.av_buffer_unref(&hw_dev);
        vproc->Release(); vpenum->Release(); vctx->Release(); vdev->Release();
        return nullptr;
    }
    void* hfc_data = ff7::field<void*>(hw_frames, ff7::BUFREF_DATA);
    ff7::field<int>(hfc_data, ff7::HWFRM_FORMAT) = ff7::AV_PIX_FMT_D3D11;
    ff7::field<int>(hfc_data, ff7::HWFRM_SW_FORMAT) = ff7::AV_PIX_FMT_NV12;
    ff7::field<int>(hfc_data, ff7::HWFRM_WIDTH) = w;
    ff7::field<int>(hfc_data, ff7::HWFRM_HEIGHT) = h;
    ff7::field<int>(hfc_data, ff7::HWFRM_POOL_SIZE) = 6;
    // AVD3D11VAFramesContext.BindFlags is at offset 8 (D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE)
    void* hfc_hwctx = ff7::field<void*>(hfc_data, ff7::HWFRM_HWCTX);
    ff7::field<UINT>(hfc_hwctx, 8) = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;

    if (ff7::g_api.av_hwframe_ctx_init(hw_frames) < 0) {
        ff7::g_api.av_buffer_unref(&hw_frames);
        ff7::g_api.av_buffer_unref(&hw_dev);
        vproc->Release(); vpenum->Release(); vctx->Release(); vdev->Release();
        return nullptr;
    }

    for (const char* enc_name : d3d11_gpu_encoder_candidates(codec_id)) {
        void* codec = ff7::g_api.avcodec_find_encoder_by_name(enc_name);
        if (!codec) continue;
        void* av_ctx = ff7::g_api.avcodec_alloc_context3(codec);
        if (!av_ctx) continue;

        int64_t bps = static_cast<int64_t>(std::max(bitrate_kbps, 500)) * 1000LL;
        ff7::field<int>(av_ctx, ff7::CTX_WIDTH) = w;
        ff7::field<int>(av_ctx, ff7::CTX_HEIGHT) = h;
        ff7::field<int>(av_ctx, ff7::CTX_PIX_FMT) = ff7::AV_PIX_FMT_D3D11;
        ff7::field<ff7::AVRational>(av_ctx, ff7::CTX_TIME_BASE) = {1, std::max(fps, 15)};
        ff7::field<ff7::AVRational>(av_ctx, ff7::CTX_FRAMERATE) = {std::max(fps, 15), 1};
        ff7::field<int64_t>(av_ctx, ff7::CTX_BIT_RATE) = bps;
        ff7::field<int64_t>(av_ctx, ff7::CTX_RC_MAX_RATE) = bps;
        ff7::field<int>(av_ctx, ff7::CTX_RC_BUF_SIZE) = static_cast<int>(std::min<int64_t>(bps / 2, 16 * 1024 * 1024));
        ff7::field<int>(av_ctx, ff7::CTX_GOP_SIZE) = std::max(fps * 2, 60);
        ff7::field<int>(av_ctx, ff7::CTX_MAX_B_FRAMES) = 0;
        ff7::field<int>(av_ctx, ff7::CTX_FLAGS) |= ff7::AV_CODEC_FLAG_LOW_DELAY;
        ff7::field<int>(av_ctx, ff7::CTX_FLAGS2) |= ff7::AV_CODEC_FLAG2_FAST;
        ff7::field<int>(av_ctx, ff7::CTX_COLOR_PRI) = ff7::AVCOL_PRI_BT709;
        ff7::field<int>(av_ctx, ff7::CTX_COLOR_TRC) = ff7::AVCOL_TRC_BT709;
        ff7::field<int>(av_ctx, ff7::CTX_COLORSPACE) = ff7::AVCOL_SPC_BT709;
        ff7::field<int>(av_ctx, ff7::CTX_COLOR_RANGE) = ff7::AVCOL_RANGE_MPEG;
        ff7::field<void*>(av_ctx, ff7::CTX_HW_FRAMES_CTX) = ff7::g_api.av_buffer_ref(hw_frames);

        void* opts = nullptr;
        std::string ename(enc_name);
        if (ename.find("_amf") != std::string::npos) {
            ff7::g_api.av_dict_set(&opts, "usage", "ultralowlatency", 0);
            ff7::g_api.av_dict_set(&opts, "quality", "speed", 0);
            ff7::g_api.av_dict_set(&opts, "latency", "1", 0);
            ff7::g_api.av_dict_set(&opts, "rc", "cbr", 0);
            ff7::g_api.av_dict_set(&opts, "header_insertion_mode", "idr", 0);
            ff7::g_api.av_dict_set(&opts, "preanalysis", "0", 0);
        } else if (ename.find("_nvenc") != std::string::npos) {
            ff7::g_api.av_dict_set(&opts, "preset", "p1", 0);
            ff7::g_api.av_dict_set(&opts, "tune", "ull", 0);
            ff7::g_api.av_dict_set(&opts, "zerolatency", "1", 0);
            ff7::g_api.av_dict_set(&opts, "rc", "cbr", 0);
            ff7::g_api.av_dict_set(&opts, "repeat_headers", "1", 0);
        } else if (ename.find("_qsv") != std::string::npos) {
            ff7::g_api.av_dict_set(&opts, "preset", "veryfast", 0);
            ff7::g_api.av_dict_set(&opts, "async_depth", "1", 0);
        }

        int rc = ff7::g_api.avcodec_open2(av_ctx, codec, &opts);
        ff7::g_api.av_dict_free(&opts);
        if (rc < 0) {
            ff7::g_api.avcodec_free_context(&av_ctx);
            continue;
        }

        auto* g = new KagamiWinGpuEncoder();
        dev->AddRef();
        ctx->AddRef();
        g->dev = dev;
        g->ctx = ctx;
        g->vdev = vdev;
        g->vctx = vctx;
        g->vpenum = vpenum;
        g->vproc = vproc;
        g->hw_dev_ctx = hw_dev;
        g->hw_frames_ctx = hw_frames;
        g->av_ctx = av_ctx;
        g->av_frame = ff7::g_api.av_frame_alloc();
        g->av_pkt = ff7::g_api.av_packet_alloc();
        g->width = w;
        g->height = h;
        g->name = std::string(enc_name) + "-d3d11-zerocopy";
        if (out_name && out_cap > 0) std::snprintf(out_name, out_cap, "%s", g->name.c_str());
        return g;
    }

    ff7::g_api.av_buffer_unref(&hw_frames);
    ff7::g_api.av_buffer_unref(&hw_dev);
    vproc->Release();
    vpenum->Release();
    vctx->Release();
    vdev->Release();
    return nullptr;
}

static int encode_gpu_d3d11_texture(
    KagamiWinGpuEncoder* g,
    ID3D11Texture2D* src_bgra_tex,
    const KagamiWinRoiBox* rois,
    int num_rois,
    int force_idr,
    uint8_t** out_data,
    int* out_len,
    int* out_is_kf)
{
    if (!g || !src_bgra_tex || !out_data || !out_len || !out_is_kf) return -1;
    *out_data = nullptr;
    *out_len = 0;
    *out_is_kf = 0;

    ff7::g_api.av_frame_unref(g->av_frame);
    if (ff7::g_api.av_hwframe_get_buffer(g->hw_frames_ctx, g->av_frame, 0) < 0) return -2;

    auto** fdata = &ff7::field<uint8_t*>(g->av_frame, ff7::FRM_DATA);
    ID3D11Texture2D* dst_nv12_tex = reinterpret_cast<ID3D11Texture2D*>(fdata[0]);
    UINT dst_slice = static_cast<UINT>(reinterpret_cast<uintptr_t>(fdata[1]));

    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC ivd = {};
    ivd.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
    ivd.Texture2D.MipSlice = 0;
    ivd.Texture2D.ArraySlice = 0;
    ID3D11VideoProcessorInputView* in_view = nullptr;
    HRESULT hr_iv = g->vdev->CreateVideoProcessorInputView(src_bgra_tex, g->vpenum, &ivd, &in_view);
    if (FAILED(hr_iv)) return -3;

    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC ovd = {};
    ovd.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2DARRAY;
    ovd.Texture2DArray.MipSlice = 0;
    ovd.Texture2DArray.FirstArraySlice = dst_slice;
    ovd.Texture2DArray.ArraySize = 1;
    ID3D11VideoProcessorOutputView* out_view = nullptr;
    HRESULT hr_ov = g->vdev->CreateVideoProcessorOutputView(dst_nv12_tex, g->vpenum, &ovd, &out_view);
    if (FAILED(hr_ov)) {
        in_view->Release();
        return -4;
    }

    RECT src_rect = {0, 0, g->width, g->height};
    g->vctx->VideoProcessorSetStreamSourceRect(g->vproc, 0, TRUE, &src_rect);
    g->vctx->VideoProcessorSetStreamDestRect(g->vproc, 0, TRUE, &src_rect);
    g->vctx->VideoProcessorSetOutputTargetRect(g->vproc, TRUE, &src_rect);

    D3D11_VIDEO_PROCESSOR_STREAM stream = {};
    stream.Enable = TRUE;
    stream.pInputSurface = in_view;

    HRESULT hr = g->vctx->VideoProcessorBlt(g->vproc, out_view, 0, 1, &stream);
    out_view->Release();
    in_view->Release();
    if (FAILED(hr)) return -5;

    ff7::g_api.av_frame_remove_side_data(g->av_frame, ff7::AV_FRAME_DATA_REGIONS_OF_INTEREST);
    if (rois && num_rois > 0) {
        int n = std::min(num_rois, 32);
        void* sd = ff7::g_api.av_frame_new_side_data(
            g->av_frame,
            ff7::AV_FRAME_DATA_REGIONS_OF_INTEREST,
            static_cast<size_t>(n) * sizeof(ff7::AVRegionOfInterest));
        if (sd) {
            auto* dst = reinterpret_cast<ff7::AVRegionOfInterest*>(ff7::field<uint8_t*>(sd, ff7::SD_DATA));
            for (int i = 0; i < n; ++i) {
                dst[i].self_size = sizeof(ff7::AVRegionOfInterest);
                dst[i].left = rois[i].left;
                dst[i].top = rois[i].top;
                dst[i].right = rois[i].right;
                dst[i].bottom = rois[i].bottom;
                dst[i].qoffset.num = rois[i].qoffset_num;
                dst[i].qoffset.den = std::max(rois[i].qoffset_den, 1);
            }
        }
    }

    ff7::field<int64_t>(g->av_frame, ff7::FRM_PTS) = g->pts++;
    if (force_idr) {
        ff7::field<int>(g->av_frame, ff7::FRM_PICT_TYPE) = ff7::AV_PICTURE_TYPE_I;
        ff7::field<int>(g->av_frame, ff7::FRM_FLAGS) |= ff7::AV_FRAME_FLAG_KEY;
    } else {
        ff7::field<int>(g->av_frame, ff7::FRM_PICT_TYPE) = ff7::AV_PICTURE_TYPE_NONE;
        ff7::field<int>(g->av_frame, ff7::FRM_FLAGS) &= ~ff7::AV_FRAME_FLAG_KEY;
    }

    int sr = ff7::g_api.avcodec_send_frame(g->av_ctx, g->av_frame);
    if (sr < 0) return -6;
    ff7::g_api.av_packet_unref(g->av_pkt);
    int rc = ff7::g_api.avcodec_receive_packet(g->av_ctx, g->av_pkt);
    if (rc == ff7::AVERROR_EAGAIN) return 1;
    if (rc < 0) return -7;

    int pkt_sz = ff7::field<int>(g->av_pkt, ff7::PKT_SIZE);
    uint8_t* pkt_data = ff7::field<uint8_t*>(g->av_pkt, ff7::PKT_DATA);
    int pkt_flags = ff7::field<int>(g->av_pkt, ff7::PKT_FLAGS);
    if (pkt_sz <= 0 || !pkt_data) {
        ff7::g_api.av_packet_unref(g->av_pkt);
        return 1;
    }
    auto* copy = static_cast<uint8_t*>(std::malloc(static_cast<size_t>(pkt_sz)));
    if (!copy) {
        ff7::g_api.av_packet_unref(g->av_pkt);
        return -8;
    }
    std::memcpy(copy, pkt_data, static_cast<size_t>(pkt_sz));
    *out_data = copy;
    *out_len = pkt_sz;
    *out_is_kf = (pkt_flags & ff7::AV_PKT_FLAG_KEY) ? 1 : 0;
    ff7::g_api.av_packet_unref(g->av_pkt);
    return 0;
}

static void destroy_gpu_d3d11_encoder(KagamiWinGpuEncoder* g) {
    if (!g) return;
    if (g->av_frame) ff7::g_api.av_frame_free(&g->av_frame);
    if (g->av_pkt) ff7::g_api.av_packet_free(&g->av_pkt);
    if (g->av_ctx) ff7::g_api.avcodec_free_context(&g->av_ctx);
    if (g->hw_frames_ctx) ff7::g_api.av_buffer_unref(&g->hw_frames_ctx);
    if (g->hw_dev_ctx) ff7::g_api.av_buffer_unref(&g->hw_dev_ctx);
    if (g->vproc) g->vproc->Release();
    if (g->vpenum) g->vpenum->Release();
    if (g->vctx) g->vctx->Release();
    if (g->vdev) g->vdev->Release();
    if (g->ctx) g->ctx->Release();
    if (g->dev) g->dev->Release();
    delete g;
}

// ============================================================================
// 3. DXGI Desktop Duplication (IDXGIOutputDuplication) + Dirty Rects + Zero-Copy GPU Encode
// ============================================================================

struct KagamiWinCapturer {
    bool use_dxgi = false;
    ID3D11Device* dev = nullptr;
    ID3D11DeviceContext* ctx = nullptr;
    IDXGIOutputDuplication* dupl = nullptr;
    ID3D11Texture2D* staging = nullptr;
    ID3D11Texture2D* gpu_copy = nullptr;
    KagamiWinGpuEncoder* gpu_enc = nullptr;
    std::vector<uint8_t> dirty_meta_buf;
    int width = 1920;
    int height = 1080;
    bool has_gpu_frame = false;

    // GDI fallback state
    HDC screen_dc = nullptr;
    HDC mem_dc = nullptr;
    HBITMAP bmp = nullptr;
    void* dib_bits = nullptr;
};

static bool usbmmidd_send_plug_ioctl(bool plug);

static bool try_bind_dxgi_output(KagamiWinCapturer* cap) {
    if (!cap->dev) {
        static const D3D_FEATURE_LEVEL kLevels[] = { D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0 };
        HRESULT hr = D3D11CreateDevice(
            nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
            D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
            kLevels, 2, D3D11_SDK_VERSION,
            &cap->dev, nullptr, &cap->ctx);
        if (FAILED(hr) || !cap->dev) return false;
    }

    IDXGIDevice* dxgi_dev = nullptr;
    IDXGIAdapter* adapter = nullptr;
    IDXGIOutput* output = nullptr;
    IDXGIOutput1* output1 = nullptr;

    bool ok = false;
    if (SUCCEEDED(cap->dev->QueryInterface(__uuidof(IDXGIDevice), reinterpret_cast<void**>(&dxgi_dev)))
        && SUCCEEDED(dxgi_dev->GetAdapter(&adapter))
        && SUCCEEDED(adapter->EnumOutputs(0, &output))
        && SUCCEEDED(output->QueryInterface(__uuidof(IDXGIOutput1), reinterpret_cast<void**>(&output1))))
    {
        DXGI_OUTPUT_DESC odesc = {};
        output->GetDesc(&odesc);
        int w = static_cast<int>(odesc.DesktopCoordinates.right - odesc.DesktopCoordinates.left);
        int h = static_cast<int>(odesc.DesktopCoordinates.bottom - odesc.DesktopCoordinates.top);
        if (w > 0 && h > 0 && SUCCEEDED(output1->DuplicateOutput(cap->dev, &cap->dupl))) {
            cap->width = w;
            cap->height = h;
            D3D11_TEXTURE2D_DESC td = {};
            td.Width = static_cast<UINT>(w);
            td.Height = static_cast<UINT>(h);
            td.MipLevels = 1;
            td.ArraySize = 1;
            td.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
            td.SampleDesc.Count = 1;
            td.Usage = D3D11_USAGE_STAGING;
            td.CPUAccessFlags = D3D11_CPU_ACCESS_READ;

            D3D11_TEXTURE2D_DESC gd = td;
            gd.Usage = D3D11_USAGE_DEFAULT;
            gd.CPUAccessFlags = 0;
            gd.BindFlags = D3D11_BIND_RENDER_TARGET;

            if (SUCCEEDED(cap->dev->CreateTexture2D(&td, nullptr, &cap->staging))
                && SUCCEEDED(cap->dev->CreateTexture2D(&gd, nullptr, &cap->gpu_copy))) {
                if (cap->gpu_enc && (cap->gpu_enc->width != (w & ~1) || cap->gpu_enc->height != (h & ~1))) {
                    destroy_gpu_d3d11_encoder(cap->gpu_enc);
                    cap->gpu_enc = nullptr;
                }
                ok = true;
            }
        }
    }

    if (output1) output1->Release();
    if (output) output->Release();
    if (adapter) adapter->Release();
    if (dxgi_dev) dxgi_dev->Release();
    return ok;
}

static bool init_dxgi_duplication(KagamiWinCapturer* cap, bool recreate_device = false) {
    if (cap->dupl) { cap->dupl->Release(); cap->dupl = nullptr; }
    if (cap->staging) { cap->staging->Release(); cap->staging = nullptr; }
    if (cap->gpu_copy) { cap->gpu_copy->Release(); cap->gpu_copy = nullptr; }
    cap->has_gpu_frame = false;

    if (recreate_device) {
        if (cap->gpu_enc) { destroy_gpu_d3d11_encoder(cap->gpu_enc); cap->gpu_enc = nullptr; }
        if (cap->ctx) { cap->ctx->Release(); cap->ctx = nullptr; }
        if (cap->dev) { cap->dev->Release(); cap->dev = nullptr; }
    }

    if (try_bind_dxgi_output(cap)) return true;

    // After a virtual display replug or mode switch, the cached DXGI adapter snapshot can be stale.
    // Recreate the D3D11 device once so DXGI picks up the newly arrived monitor cleanly.
    if (!recreate_device && cap->dev) {
        if (cap->gpu_enc) { destroy_gpu_d3d11_encoder(cap->gpu_enc); cap->gpu_enc = nullptr; }
        if (cap->ctx) { cap->ctx->Release(); cap->ctx = nullptr; }
        if (cap->dev) { cap->dev->Release(); cap->dev = nullptr; }
        return try_bind_dxgi_output(cap);
    }
    return false;
}

static bool init_gdi_fallback(KagamiWinCapturer* cap) {
    cap->width = std::max(GetSystemMetrics(SM_CXSCREEN), 640);
    cap->height = std::max(GetSystemMetrics(SM_CYSCREEN), 480);
    cap->screen_dc = GetDC(nullptr);
    if (!cap->screen_dc) return false;
    cap->mem_dc = CreateCompatibleDC(cap->screen_dc);
    if (!cap->mem_dc) return false;

    BITMAPINFO bmi = {};
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = cap->width;
    bmi.bmiHeader.biHeight = -cap->height; // top-down BGRA
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;
    cap->bmp = CreateDIBSection(cap->screen_dc, &bmi, DIB_RGB_COLORS, &cap->dib_bits, nullptr, 0);
    if (!cap->bmp || !cap->dib_bits) return false;
    SelectObject(cap->mem_dc, cap->bmp);
    return true;
}

static const char* classify_hcursor(HCURSOR h) {
    if (!h) return "default";
    static HCURSOR c_ibeam = LoadCursorA(nullptr, IDC_IBEAM);
    static HCURSOR c_hand = LoadCursorA(nullptr, IDC_HAND);
    static HCURSOR c_we = LoadCursorA(nullptr, IDC_SIZEWE);
    static HCURSOR c_ns = LoadCursorA(nullptr, IDC_SIZENS);
    static HCURSOR c_nwse = LoadCursorA(nullptr, IDC_SIZENWSE);
    static HCURSOR c_nesw = LoadCursorA(nullptr, IDC_SIZENESW);
    static HCURSOR c_all = LoadCursorA(nullptr, IDC_SIZEALL);
    static HCURSOR c_wait = LoadCursorA(nullptr, IDC_WAIT);
    static HCURSOR c_app = LoadCursorA(nullptr, IDC_APPSTARTING);
    static HCURSOR c_cross = LoadCursorA(nullptr, IDC_CROSS);
    static HCURSOR c_no = LoadCursorA(nullptr, IDC_NO);

    if (h == c_ibeam) return "text";
    if (h == c_hand) return "pointer";
    if (h == c_we) return "ew-resize";
    if (h == c_ns) return "ns-resize";
    if (h == c_nwse) return "nwse-resize";
    if (h == c_nesw) return "nesw-resize";
    if (h == c_all) return "move";
    if (h == c_wait || h == c_app) return "wait";
    if (h == c_cross) return "crosshair";
    if (h == c_no) return "not-allowed";
    return "default";
}

extern "C" {

KagamiWinCapturer* kagami_win_cap_create(int* out_w, int* out_h) {
    auto* cap = new KagamiWinCapturer();
    bool dxgi_ok = init_dxgi_duplication(cap);
    if (!dxgi_ok && usbmmidd_send_plug_ioctl(true)) {
        // Headless boot self-healing: plug in virtual monitor if none was attached yet.
        for (int attempt = 0; attempt < 25 && !dxgi_ok; ++attempt) {
            Sleep(50);
            dxgi_ok = init_dxgi_duplication(cap, true);
        }
    }
    if (dxgi_ok) {
        cap->use_dxgi = true;
    } else if (init_gdi_fallback(cap)) {
        cap->use_dxgi = false;
    } else {
        delete cap;
        return nullptr;
    }
    if (out_w) *out_w = cap->width;
    if (out_h) *out_h = cap->height;
    return cap;
}

int kagami_win_cap_has_gpu_enc(KagamiWinCapturer* cap) {
    return (cap && cap->gpu_enc) ? 1 : 0;
}

int kagami_win_cap_init_gpu_enc(
    KagamiWinCapturer* cap,
    int fps,
    int codec_id,
    int bitrate_kbps,
    char* out_name,
    int out_cap)
{
    if (!cap || !cap->use_dxgi || !cap->dev || !cap->ctx) return -1;
    destroy_gpu_d3d11_encoder(cap->gpu_enc);
    cap->gpu_enc = create_gpu_d3d11_encoder(
        cap->dev, cap->ctx, cap->width, cap->height, fps, codec_id, bitrate_kbps, out_name, out_cap);
    return cap->gpu_enc ? 0 : -2;
}

void kagami_win_cap_gpu_enc_set_bitrate(KagamiWinCapturer* cap, int bitrate_kbps) {
    if (!cap || !cap->gpu_enc || !cap->gpu_enc->av_ctx) return;
    int64_t bps = static_cast<int64_t>(std::max(bitrate_kbps, 500)) * 1000LL;
    ff7::field<int64_t>(cap->gpu_enc->av_ctx, ff7::CTX_BIT_RATE) = bps;
    ff7::field<int64_t>(cap->gpu_enc->av_ctx, ff7::CTX_RC_MAX_RATE) = bps;
    ff7::field<int>(cap->gpu_enc->av_ctx, ff7::CTX_RC_BUF_SIZE) = static_cast<int>(std::min<int64_t>(bps / 2, 16 * 1024 * 1024));
}

int kagami_win_cap_encode_last_gpu(
    KagamiWinCapturer* cap,
    const KagamiWinRoiBox* rois,
    int num_rois,
    int force_idr,
    uint8_t** out_data,
    int* out_len,
    int* out_is_kf)
{
    if (!cap || !cap->gpu_enc || !cap->gpu_copy) return -1;
    if (!cap->has_gpu_frame) return 1;
    return encode_gpu_d3d11_texture(
        cap->gpu_enc, cap->gpu_copy, rois, num_rois, force_idr, out_data, out_len, out_is_kf);
}

int kagami_win_cap_grab(
    KagamiWinCapturer* cap,
    uint8_t* out_bgra,
    int buf_bytes,
    int need_cpu_copy,
    int timeout_ms,
    int* out_w,
    int* out_h,
    int* out_changed,
    int* out_cursor_visible,
    char* out_cursor_name,
    int cursor_name_cap,
    KagamiWinRect* out_dirty_rects,
    int max_dirty_rects,
    int* out_num_dirty)
{
    if (!cap) return -1;
    if (out_changed) *out_changed = 0;
    if (out_num_dirty) *out_num_dirty = 0;

    // Extract 0 ms native Windows hardware cursor visibility & shape
    CURSORINFO ci = {};
    ci.cbSize = sizeof(CURSORINFO);
    if (GetCursorInfo(&ci)) {
        if (out_cursor_visible) *out_cursor_visible = (ci.flags & CURSOR_SHOWING) ? 1 : 0;
        if (out_cursor_name && cursor_name_cap > 0) {
            std::snprintf(out_cursor_name, cursor_name_cap, "%s", classify_hcursor(ci.hCursor));
        }
    }

    if (cap->use_dxgi) {
        if (!cap->dupl) {
            if (!init_dxgi_duplication(cap, true)) {
                Sleep(25);
                if (out_w) *out_w = cap->width;
                if (out_h) *out_h = cap->height;
                return 0;
            }
        }
        IDXGIResource* res = nullptr;
        DXGI_OUTDUPL_FRAME_INFO info = {};
        HRESULT hr = cap->dupl->AcquireNextFrame(static_cast<UINT>(timeout_ms), &info, &res);
        if (hr == DXGI_ERROR_WAIT_TIMEOUT) {
            if (out_w) *out_w = cap->width;
            if (out_h) *out_h = cap->height;
            return 0;
        }
        if (hr == DXGI_ERROR_ACCESS_LOST || hr == DXGI_ERROR_DEVICE_REMOVED
            || hr == DXGI_ERROR_DEVICE_RESET || FAILED(hr) || !res)
        {
            if (res) res->Release();
            init_dxgi_duplication(cap, hr != DXGI_ERROR_ACCESS_LOST);
            if (out_w) *out_w = cap->width;
            if (out_h) *out_h = cap->height;
            return 0;
        }

        // Skip pointer-only updates with zero pixel changes (still emitted fresh cursor shape above!)
        bool has_pixel_update = (info.LastPresentTime.QuadPart != 0) || (info.TotalMetadataBufferSize > 0) || !cap->has_gpu_frame;
        if (has_pixel_update) {
            // Query exact hardware DWM dirty rects so ST-444 only scans mutated UI regions!
            if (out_dirty_rects && max_dirty_rects > 0 && info.TotalMetadataBufferSize > 0) {
                if (cap->dirty_meta_buf.size() < info.TotalMetadataBufferSize) {
                    cap->dirty_meta_buf.resize(info.TotalMetadataBufferSize);
                }
                UINT dirty_bytes = 0;
                if (SUCCEEDED(cap->dupl->GetFrameDirtyRects(
                        static_cast<UINT>(cap->dirty_meta_buf.size()),
                        reinterpret_cast<RECT*>(cap->dirty_meta_buf.data()),
                        &dirty_bytes)))
                {
                    int n = static_cast<int>(dirty_bytes / sizeof(RECT));
                    int emit = std::min(n, max_dirty_rects);
                    const RECT* r = reinterpret_cast<const RECT*>(cap->dirty_meta_buf.data());
                    for (int i = 0; i < emit; ++i) {
                        out_dirty_rects[i].x = r[i].left;
                        out_dirty_rects[i].y = r[i].top;
                        out_dirty_rects[i].w = std::max<int32_t>(r[i].right - r[i].left, 0);
                        out_dirty_rects[i].h = std::max<int32_t>(r[i].bottom - r[i].top, 0);
                    }
                    if (out_num_dirty) *out_num_dirty = emit;
                }
            }

            ID3D11Texture2D* tex = nullptr;
            if (SUCCEEDED(res->QueryInterface(__uuidof(ID3D11Texture2D), reinterpret_cast<void**>(&tex)))) {
                // VRAM -> VRAM DMA copy (<0.05 ms) for Zero-Copy D3D11VideoProcessor + AMF/NVENC encode!
                if (cap->gpu_copy) {
                    cap->ctx->CopyResource(cap->gpu_copy, tex);
                    cap->has_gpu_frame = true;
                }
                if (need_cpu_copy && out_bgra) {
                    cap->ctx->CopyResource(cap->staging, tex);
                    D3D11_MAPPED_SUBRESOURCE map = {};
                    if (SUCCEEDED(cap->ctx->Map(cap->staging, 0, D3D11_MAP_READ, 0, &map))) {
                        int row_bytes = cap->width * 4;
                        if (buf_bytes >= row_bytes * cap->height) {
                            for (int y = 0; y < cap->height; ++y) {
                                std::memcpy(
                                    out_bgra + static_cast<size_t>(y) * row_bytes,
                                    static_cast<const uint8_t*>(map.pData) + static_cast<size_t>(y) * map.RowPitch,
                                    static_cast<size_t>(row_bytes));
                            }
                        }
                        cap->ctx->Unmap(cap->staging, 0);
                    }
                }
                if (out_changed) *out_changed = 1;
                tex->Release();
            }
        }
        res->Release();
        cap->dupl->ReleaseFrame();
        if (out_w) *out_w = cap->width;
        if (out_h) *out_h = cap->height;
        return 0;
    }

    // GDI fallback path (e.g., active RDP session or Session 0)
    int cur_w = std::max(GetSystemMetrics(SM_CXSCREEN), 640);
    int cur_h = std::max(GetSystemMetrics(SM_CYSCREEN), 480);
    if (cur_w != cap->width || cur_h != cap->height) {
        if (cap->bmp) { DeleteObject(cap->bmp); cap->bmp = nullptr; }
        if (cap->mem_dc) { DeleteDC(cap->mem_dc); cap->mem_dc = nullptr; }
        if (cap->screen_dc) { ReleaseDC(nullptr, cap->screen_dc); cap->screen_dc = nullptr; }
        init_gdi_fallback(cap);
    }
    if (out_bgra && cap->mem_dc && BitBlt(cap->mem_dc, 0, 0, cap->width, cap->height, cap->screen_dc, 0, 0, SRCCOPY)) {
        int needed = cap->width * cap->height * 4;
        if (buf_bytes >= needed) {
            std::memcpy(out_bgra, cap->dib_bits, static_cast<size_t>(needed));
            if (out_changed) *out_changed = 1;
        }
    }
    if (out_w) *out_w = cap->width;
    if (out_h) *out_h = cap->height;
    return 0;
}

void kagami_win_cap_destroy(KagamiWinCapturer* cap) {
    if (!cap) return;
    destroy_gpu_d3d11_encoder(cap->gpu_enc);
    if (cap->dupl) cap->dupl->Release();
    if (cap->gpu_copy) cap->gpu_copy->Release();
    if (cap->staging) cap->staging->Release();
    if (cap->ctx) cap->ctx->Release();
    if (cap->dev) cap->dev->Release();
    if (cap->bmp) DeleteObject(cap->bmp);
    if (cap->mem_dc) DeleteDC(cap->mem_dc);
    if (cap->screen_dc) ReleaseDC(nullptr, cap->screen_dc);
    delete cap;
}

} // extern "C"

// ============================================================================
// 3b. Dynamic Arbitrary Window Resolution (usbmmIdd IOCTL + ChangeDisplaySettingsExW)
//     & Per-Monitor Windows 11 HiDPI Scaling (DISPLAYCONFIG_DEVICE_INFO_SET_DPI_SCALE)
// ============================================================================

static std::mutex g_display_mu;
static bool g_display_mode_modified = false;
static DEVMODEW g_orig_display_mode = {};
static bool g_orig_display_saved = false;
static bool g_usbmm_default_saved = false;
static std::wstring g_orig_usbmm_default;
static bool g_orig_dpi_saved = false;
static INT32 g_orig_dpi_rel = 0;

static const GUID kUsbmmIddInterfaceGuid = {
    0xb5ffd75f, 0xda40, 0x4353, {0x8f, 0xf8, 0xb6, 0xda, 0xf6, 0xf1, 0xd8, 0xca}
};
static constexpr DWORD kUsbmmIddPlugIoctl = 2307084u; // 0x0023340C
static constexpr wchar_t kUsbmmMonitorsKey[] =
    L"SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\WUDF\\Services\\usbmmIdd\\Parameters\\Monitors";

static bool usbmmidd_send_plug_ioctl(bool plug) {
    HDEVINFO hdev = SetupDiGetClassDevsW(
        &kUsbmmIddInterfaceGuid, nullptr, nullptr, DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
    if (hdev == INVALID_HANDLE_VALUE) return false;

    bool ok = false;
    SP_DEVICE_INTERFACE_DATA ifd = {};
    ifd.cbSize = sizeof(ifd);
    if (SetupDiEnumDeviceInterfaces(hdev, nullptr, &kUsbmmIddInterfaceGuid, 0, &ifd)) {
        DWORD req = 0;
        SetupDiGetDeviceInterfaceDetailW(hdev, &ifd, nullptr, 0, &req, nullptr);
        if (req >= sizeof(SP_DEVICE_INTERFACE_DETAIL_DATA_W)) {
            std::vector<uint8_t> buf(req, 0);
            auto* detail = reinterpret_cast<SP_DEVICE_INTERFACE_DETAIL_DATA_W*>(buf.data());
            detail->cbSize = sizeof(SP_DEVICE_INTERFACE_DETAIL_DATA_W);
            if (SetupDiGetDeviceInterfaceDetailW(hdev, &ifd, detail, req, &req, nullptr)) {
                HANDLE fh = CreateFileW(
                    detail->DevicePath,
                    GENERIC_READ | GENERIC_WRITE,
                    FILE_SHARE_READ | FILE_SHARE_WRITE,
                    nullptr,
                    OPEN_EXISTING,
                    0,
                    nullptr);
                if (fh != INVALID_HANDLE_VALUE) {
                    uint8_t cmd[4] = { static_cast<uint8_t>(plug ? 0x10 : 0x00), 0, 0, 0 };
                    DWORD ret = 0;
                    ok = (DeviceIoControl(fh, kUsbmmIddPlugIoctl, cmd, sizeof(cmd), nullptr, 0, &ret, nullptr) != 0);
                    CloseHandle(fh);
                }
            }
        }
    }
    SetupDiDestroyDeviceInfoList(hdev);
    return ok;
}

static bool find_exact_display_mode(int target_w, int target_h, int target_fps, DEVMODEW* out_dm) {
    bool found = false;
    double best_fps_diff = 1e18;
    DEVMODEW best = {};
    for (DWORD i = 0;; ++i) {
        DEVMODEW dm = {};
        dm.dmSize = sizeof(DEVMODEW);
        if (!EnumDisplaySettingsW(nullptr, i, &dm)) break;
        if (dm.dmBitsPerPel < 32 || dm.dmDisplayFrequency < 59) continue;
        if (static_cast<int>(dm.dmPelsWidth) == target_w && static_cast<int>(dm.dmPelsHeight) == target_h) {
            double diff = std::fabs(static_cast<double>(dm.dmDisplayFrequency) - static_cast<double>(target_fps));
            if (diff < best_fps_diff) {
                best_fps_diff = diff;
                best = dm;
                found = true;
            }
        }
    }
    if (found && out_dm) *out_dm = best;
    return found;
}

static bool usbmmidd_inject_custom_mode(int target_w, int target_h, int target_fps, DEVMODEW* out_dm) {
    HKEY hkey = nullptr;
    if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, kUsbmmMonitorsKey, 0, KEY_READ | KEY_SET_VALUE, &hkey) != ERROR_SUCCESS) {
        return false;
    }

    if (!g_usbmm_default_saved) {
        wchar_t cur_def[64] = {};
        DWORD sz = sizeof(cur_def);
        DWORD type = 0;
        if (RegQueryValueExW(hkey, L"", nullptr, &type, reinterpret_cast<LPBYTE>(cur_def), &sz) == ERROR_SUCCESS
            && type == REG_SZ)
        {
            g_orig_usbmm_default = cur_def;
        } else {
            g_orig_usbmm_default = L"1920,1080";
        }
        g_usbmm_default_saved = true;
    }

    wchar_t mode_str[32] = {};
    std::swprintf(mode_str, 32, L"%d,%d", target_w, target_h);
    DWORD bytes = static_cast<DWORD>((std::wcslen(mode_str) + 1) * sizeof(wchar_t));
    LONG r1 = RegSetValueExW(hkey, L"9", 0, REG_SZ, reinterpret_cast<const BYTE*>(mode_str), bytes);
    LONG r2 = RegSetValueExW(hkey, L"", 0, REG_SZ, reinterpret_cast<const BYTE*>(mode_str), bytes);
    RegCloseKey(hkey);
    if (r1 != ERROR_SUCCESS && r2 != ERROR_SUCCESS) return false;

    if (!usbmmidd_send_plug_ioctl(false)) return false;
    Sleep(120);
    if (!usbmmidd_send_plug_ioctl(true)) return false;

    for (int i = 0; i < 40; ++i) {
        Sleep(40);
        if (find_exact_display_mode(target_w, target_h, target_fps, out_dm)) {
            return true;
        }
    }
    return false;
}

struct KagamiDpiScaleGet {
    DISPLAYCONFIG_DEVICE_INFO_HEADER header;
    INT32 minScaleRel;
    INT32 curScaleRel;
    INT32 maxScaleRel;
};

struct KagamiDpiScaleSet {
    DISPLAYCONFIG_DEVICE_INFO_HEADER header;
    INT32 scaleRel;
};

static bool apply_display_dpi_scale(float scale) {
    if (scale < 0.9f) return false;
    static const int kStdDpi[] = {100, 125, 150, 175, 200, 225, 250, 300};
    int pct = std::clamp(static_cast<int>(std::lround(scale * 4.0f)) * 25, 100, 250);
    int target_idx = 0;
    for (int i = 0; i < 8; ++i) {
        if (kStdDpi[i] == pct) { target_idx = i; break; }
    }

    UINT32 path_cnt = 0, mode_cnt = 0;
    if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &path_cnt, &mode_cnt) != ERROR_SUCCESS
        || path_cnt == 0)
    {
        return false;
    }
    std::vector<DISPLAYCONFIG_PATH_INFO> paths(path_cnt);
    std::vector<DISPLAYCONFIG_MODE_INFO> modes(mode_cnt);
    if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &path_cnt, paths.data(), &mode_cnt, modes.data(), nullptr) != ERROR_SUCCESS
        || path_cnt == 0)
    {
        return false;
    }

    KagamiDpiScaleGet g = {};
    g.header.type = static_cast<DISPLAYCONFIG_DEVICE_INFO_TYPE>(-3);
    g.header.size = sizeof(g);
    g.header.adapterId = paths[0].sourceInfo.adapterId;
    g.header.id = paths[0].sourceInfo.id;
    if (DisplayConfigGetDeviceInfo(&g.header) != ERROR_SUCCESS) return false;

    if (!g_orig_dpi_saved) {
        g_orig_dpi_rel = g.curScaleRel;
        g_orig_dpi_saved = true;
    }

    int rec_idx = -g.minScaleRel;
    INT32 rel = std::clamp(static_cast<INT32>(target_idx - rec_idx), g.minScaleRel, g.maxScaleRel);
    if (rel == g.curScaleRel) return true;

    KagamiDpiScaleSet s = {};
    s.header.type = static_cast<DISPLAYCONFIG_DEVICE_INFO_TYPE>(-4);
    s.header.size = sizeof(s);
    s.header.adapterId = paths[0].sourceInfo.adapterId;
    s.header.id = paths[0].sourceInfo.id;
    s.scaleRel = rel;
    return DisplayConfigSetDeviceInfo(&s.header) == ERROR_SUCCESS;
}

static void restore_display_dpi_scale() {
    if (!g_orig_dpi_saved) return;
    UINT32 path_cnt = 0, mode_cnt = 0;
    if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &path_cnt, &mode_cnt) != ERROR_SUCCESS
        || path_cnt == 0)
    {
        return;
    }
    std::vector<DISPLAYCONFIG_PATH_INFO> paths(path_cnt);
    std::vector<DISPLAYCONFIG_MODE_INFO> modes(mode_cnt);
    if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &path_cnt, paths.data(), &mode_cnt, modes.data(), nullptr) == ERROR_SUCCESS
        && path_cnt > 0)
    {
        KagamiDpiScaleSet s = {};
        s.header.type = static_cast<DISPLAYCONFIG_DEVICE_INFO_TYPE>(-4);
        s.header.size = sizeof(s);
        s.header.adapterId = paths[0].sourceInfo.adapterId;
        s.header.id = paths[0].sourceInfo.id;
        s.scaleRel = g_orig_dpi_rel;
        DisplayConfigSetDeviceInfo(&s.header);
    }
    g_orig_dpi_saved = false;
}

extern "C" {

int kagami_win_set_display_mode(
    int target_w,
    int target_h,
    int target_fps,
    float target_scale,
    int* out_w,
    int* out_h)
{
    std::lock_guard<std::mutex> lk(g_display_mu);

    int req_w = std::clamp(target_w & ~1, 640, 3840);
    int req_h = std::clamp(target_h & ~1, 480, 2160);
    int req_fps = std::clamp(target_fps, 59, 240);

    DEVMODEW cur = {};
    cur.dmSize = sizeof(DEVMODEW);
    if (!EnumDisplaySettingsW(nullptr, ENUM_CURRENT_SETTINGS, &cur)) return -1;

    if (!g_orig_display_saved) {
        g_orig_display_mode = cur;
        g_orig_display_saved = true;
    }

    // Fast path: already at exact target resolution and high refresh rate
    if (static_cast<int>(cur.dmPelsWidth) == req_w && static_cast<int>(cur.dmPelsHeight) == req_h
        && cur.dmDisplayFrequency >= 59)
    {
        apply_display_dpi_scale(target_scale);
        if (out_w) *out_w = req_w;
        if (out_h) *out_h = req_h;
        return 0;
    }

    // Tier 1: Direct exact mode match in EnumDisplaySettingsW (<30 ms, zero flicker)
    DEVMODEW chosen = {};
    bool found = find_exact_display_mode(req_w, req_h, req_fps, &chosen);

    // Tier 2: Pixel-exact arbitrary mode injection via usbmmIdd IOCTL (~250 ms)
    if (!found) {
        found = usbmmidd_inject_custom_mode(req_w, req_h, req_fps, &chosen);
    }

    // Tier 3: Universal physical monitor fallback (best aspect-ratio >=59 Hz preset)
    if (!found) {
        double best_score = 1e18;
        double target_aspect = static_cast<double>(req_w) / static_cast<double>(req_h);
        for (DWORD i = 0;; ++i) {
            DEVMODEW dm = {};
            dm.dmSize = sizeof(DEVMODEW);
            if (!EnumDisplaySettingsW(nullptr, i, &dm)) break;
            if (dm.dmBitsPerPel < 32 || dm.dmPelsWidth < 640 || dm.dmPelsHeight < 480) continue;
            if (dm.dmDisplayFrequency < 59) continue;

            double dw = static_cast<double>(dm.dmPelsWidth) - static_cast<double>(req_w);
            double dh = static_cast<double>(dm.dmPelsHeight) - static_cast<double>(req_h);
            double aspect = static_cast<double>(dm.dmPelsWidth) / static_cast<double>(dm.dmPelsHeight);
            double aspect_pen = std::fabs(aspect - target_aspect) * 4000.0;
            double fps_pen = std::fabs(static_cast<double>(dm.dmDisplayFrequency) - static_cast<double>(req_fps)) * 2.0;
            double score = std::sqrt(dw * dw + dh * dh) + aspect_pen + fps_pen;
            if (score < best_score) {
                best_score = score;
                chosen = dm;
                found = true;
            }
        }
    }
    if (!found) return -2;

    chosen.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY | DM_BITSPERPEL;
    LONG rc = ChangeDisplaySettingsExW(nullptr, &chosen, nullptr, 0, nullptr);
    if (rc != DISP_CHANGE_SUCCESSFUL) return static_cast<int>(rc);

    g_display_mode_modified = true;
    apply_display_dpi_scale(target_scale);

    DEVMODEW after = {};
    after.dmSize = sizeof(DEVMODEW);
    if (EnumDisplaySettingsW(nullptr, ENUM_CURRENT_SETTINGS, &after)) {
        if (out_w) *out_w = static_cast<int>(after.dmPelsWidth);
        if (out_h) *out_h = static_cast<int>(after.dmPelsHeight);
    } else {
        if (out_w) *out_w = static_cast<int>(chosen.dmPelsWidth);
        if (out_h) *out_h = static_cast<int>(chosen.dmPelsHeight);
    }
    return 0;
}

void kagami_win_restore_display_mode() {
    std::lock_guard<std::mutex> lk(g_display_mu);
    if (g_usbmm_default_saved) {
        HKEY hkey = nullptr;
        if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, kUsbmmMonitorsKey, 0, KEY_SET_VALUE, &hkey) == ERROR_SUCCESS) {
            DWORD bytes = static_cast<DWORD>((g_orig_usbmm_default.size() + 1) * sizeof(wchar_t));
            RegSetValueExW(
                hkey, L"", 0, REG_SZ,
                reinterpret_cast<const BYTE*>(g_orig_usbmm_default.c_str()), bytes);
            RegCloseKey(hkey);
        }
        g_usbmm_default_saved = false;
    }
    if (g_display_mode_modified && g_orig_display_saved) {
        DEVMODEW orig = g_orig_display_mode;
        orig.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY | DM_BITSPERPEL;
        ChangeDisplaySettingsExW(nullptr, &orig, nullptr, 0, nullptr);
        g_display_mode_modified = false;
        g_orig_display_saved = false;
    } else if (g_display_mode_modified) {
        ChangeDisplaySettingsExW(nullptr, nullptr, nullptr, 0, nullptr);
        g_display_mode_modified = false;
    }
    restore_display_dpi_scale();
}

// Direct D3D11 Zero-Copy GPU Encode Benchmark (runs on standalone D3D11 device + VideoProcessor + AMF/NVENC/QSV)
int kagami_win_bench_gpu_zerocopy(
    int width,
    int height,
    int frames,
    int codec_id,
    double* out_gpu_ms_per_frame,
    double* out_cpu_ms_per_frame,
    char* out_gpu_enc_name,
    int name_cap)
{
    if (!ff7::ensure_loaded()) return -1;
    int w = std::max(width & ~1, 64);
    int h = std::max(height & ~1, 64);

    // 1. Create synthetic test BGRA frame (crisp colored UI + gradient)
    std::vector<uint8_t> bgra(static_cast<size_t>(w) * h * 4);
    for (int y = 0; y < h; ++y) {
        for (int x = 0; x < w; ++x) {
            size_t off = (static_cast<size_t>(y) * w + x) * 4;
            bgra[off + 0] = static_cast<uint8_t>((x * 255) / w);
            bgra[off + 1] = static_cast<uint8_t>((y * 255) / h);
            bgra[off + 2] = static_cast<uint8_t>(((x ^ y) & 0x3F) * 4);
            bgra[off + 3] = 255;
        }
    }

    LARGE_INTEGER freq = {};
    QueryPerformanceFrequency(&freq);

    // 2. Measure CPU-Copy path (sws_scale BGRA->NV12 + CPU->GPU AMF/NVENC upload)
    char cpu_name[64] = {};
    KagamiWinEncoder* cpu_enc = kagami_win_enc_create(w, h, 60, codec_id, 24000, cpu_name, sizeof(cpu_name));
    if (cpu_enc && out_cpu_ms_per_frame) {
        // Warmup 3 frames
        for (int i = 0; i < 3; ++i) {
            uint8_t* p = nullptr; int l = 0, kf = 0;
            kagami_win_enc_encode(cpu_enc, bgra.data(), w * 4, nullptr, 0, i == 0 ? 1 : 0, &p, &l, &kf);
            if (p) std::free(p);
        }
        LARGE_INTEGER t0 = {}, t1 = {};
        QueryPerformanceCounter(&t0);
        for (int i = 0; i < frames; ++i) {
            uint8_t* p = nullptr; int l = 0, kf = 0;
            kagami_win_enc_encode(cpu_enc, bgra.data(), w * 4, nullptr, 0, 0, &p, &l, &kf);
            if (p) std::free(p);
        }
        QueryPerformanceCounter(&t1);
        *out_cpu_ms_per_frame = (static_cast<double>(t1.QuadPart - t0.QuadPart) * 1000.0 / freq.QuadPart) / frames;
        kagami_win_enc_destroy(cpu_enc);
    }

    // 3. Measure TRUE Zero-Copy GPU path (VRAM BGRA Texture -> D3D11VideoProcessor NV12 -> AV_PIX_FMT_D3D11 AMF/NVENC)
    ID3D11Device* dev = nullptr;
    ID3D11DeviceContext* ctx = nullptr;
    static const D3D_FEATURE_LEVEL kLevels[] = { D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0 };
    if (FAILED(D3D11CreateDevice(
            nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
            D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
            kLevels, 2, D3D11_SDK_VERSION, &dev, nullptr, &ctx)))
    {
        return -2;
    }

    D3D11_TEXTURE2D_DESC td = {};
    td.Width = static_cast<UINT>(w);
    td.Height = static_cast<UINT>(h);
    td.MipLevels = 1;
    td.ArraySize = 1;
    td.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    td.SampleDesc.Count = 1;
    td.Usage = D3D11_USAGE_DEFAULT;
    td.BindFlags = D3D11_BIND_RENDER_TARGET;
    D3D11_SUBRESOURCE_DATA init_data = {bgra.data(), static_cast<UINT>(w * 4), 0};
    ID3D11Texture2D* gpu_tex = nullptr;
    if (FAILED(dev->CreateTexture2D(&td, &init_data, &gpu_tex))) {
        ctx->Release(); dev->Release();
        return -3;
    }

    KagamiWinGpuEncoder* gpu_enc = create_gpu_d3d11_encoder(dev, ctx, w, h, 60, codec_id, 24000, out_gpu_enc_name, name_cap);
    if (!gpu_enc) {
        gpu_tex->Release(); ctx->Release(); dev->Release();
        return -4;
    }

    // Warmup 3 frames
    for (int i = 0; i < 3; ++i) {
        uint8_t* p = nullptr; int l = 0, kf = 0;
        encode_gpu_d3d11_texture(gpu_enc, gpu_tex, nullptr, 0, i == 0 ? 1 : 0, &p, &l, &kf);
        if (p) std::free(p);
    }

    LARGE_INTEGER gt0 = {}, gt1 = {};
    QueryPerformanceCounter(&gt0);
    int encoded = 0;
    for (int i = 0; i < frames; ++i) {
        uint8_t* p = nullptr; int l = 0, kf = 0;
        int rc = encode_gpu_d3d11_texture(gpu_enc, gpu_tex, nullptr, 0, 0, &p, &l, &kf);
        if (rc == 0 && p && l > 0) encoded++;
        if (p) std::free(p);
    }
    QueryPerformanceCounter(&gt1);
    if (out_gpu_ms_per_frame) {
        *out_gpu_ms_per_frame = (static_cast<double>(gt1.QuadPart - gt0.QuadPart) * 1000.0 / freq.QuadPart) / std::max(encoded, 1);
    }

    destroy_gpu_d3d11_encoder(gpu_enc);
    gpu_tex->Release();
    ctx->Release();
    dev->Release();
    return encoded > 0 ? 0 : -5;
}

} // extern "C"

// ============================================================================
// 4. Win32 Kernel Input Injection (SendInput: Absolute, Raw FPS, Wheel, AT Scancodes)
// ============================================================================

static void evdev_to_scancode(uint16_t evdev, WORD* scan, DWORD* ext_flag) {
    *ext_flag = 0;
    if (evdev <= 88) {
        *scan = evdev;
        return;
    }
    *ext_flag = KEYEVENTF_EXTENDEDKEY;
    switch (evdev) {
        case 96:  *scan = 0x1C; break; // KP_ENTER
        case 97:  *scan = 0x1D; break; // RIGHTCTRL
        case 98:  *scan = 0x35; break; // KPSLASH
        case 100: *scan = 0x38; break; // RIGHTALT
        case 102: *scan = 0x47; break; // HOME
        case 103: *scan = 0x48; break; // UP
        case 104: *scan = 0x49; break; // PAGEUP
        case 105: *scan = 0x4B; break; // LEFT
        case 106: *scan = 0x4D; break; // RIGHT
        case 107: *scan = 0x4F; break; // END
        case 108: *scan = 0x50; break; // DOWN
        case 109: *scan = 0x51; break; // PAGEDOWN
        case 110: *scan = 0x52; break; // INSERT
        case 111: *scan = 0x53; break; // DELETE
        case 125: *scan = 0x5B; break; // LEFTMETA (Left Win)
        case 126: *scan = 0x5C; break; // RIGHTMETA (Right Win)
        case 127: *scan = 0x5D; break; // COMPOSE / Apps Menu
        default:  *scan = 0; *ext_flag = 0; break;
    }
}

extern "C" {

void kagami_win_mouse_move(float x_norm, float y_norm) {
    INPUT inp = {};
    inp.type = INPUT_MOUSE;
    inp.mi.dx = static_cast<LONG>(std::clamp(x_norm, 0.0f, 1.0f) * 65535.0f);
    inp.mi.dy = static_cast<LONG>(std::clamp(y_norm, 0.0f, 1.0f) * 65535.0f);
    inp.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
    SendInput(1, &inp, sizeof(INPUT));
}

void kagami_win_mouse_move_rel(float dx, float dy) {
    INPUT inp = {};
    inp.type = INPUT_MOUSE;
    inp.mi.dx = static_cast<LONG>(std::lround(dx));
    inp.mi.dy = static_cast<LONG>(std::lround(dy));
    inp.mi.dwFlags = MOUSEEVENTF_MOVE;
    SendInput(1, &inp, sizeof(INPUT));
}

void kagami_win_mouse_button(uint8_t button, int pressed, float x_norm, float y_norm) {
    if (x_norm >= 0.0f && y_norm >= 0.0f) {
        kagami_win_mouse_move(x_norm, y_norm);
    }
    INPUT inp = {};
    inp.type = INPUT_MOUSE;
    switch (button) {
        case 1: inp.mi.dwFlags = pressed ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP; break;
        case 2: inp.mi.dwFlags = pressed ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP; break;
        case 3: inp.mi.dwFlags = pressed ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP; break;
        default: return;
    }
    SendInput(1, &inp, sizeof(INPUT));
}

void kagami_win_mouse_scroll(float dx, float dy) {
    if (std::fabs(dy) > 0.001f) {
        INPUT inp = {};
        inp.type = INPUT_MOUSE;
        inp.mi.dwFlags = MOUSEEVENTF_WHEEL;
        inp.mi.mouseData = static_cast<DWORD>(static_cast<int32_t>(std::lround(dy * 120.0f)));
        SendInput(1, &inp, sizeof(INPUT));
    }
    if (std::fabs(dx) > 0.001f) {
        INPUT inp = {};
        inp.type = INPUT_MOUSE;
        inp.mi.dwFlags = MOUSEEVENTF_HWHEEL;
        inp.mi.mouseData = static_cast<DWORD>(static_cast<int32_t>(std::lround(dx * 120.0f)));
        SendInput(1, &inp, sizeof(INPUT));
    }
}

void kagami_win_key(uint16_t evdev_code, int pressed) {
    WORD scan = 0;
    DWORD ext = 0;
    evdev_to_scancode(evdev_code, &scan, &ext);
    if (scan == 0) return;
    INPUT inp = {};
    inp.type = INPUT_KEYBOARD;
    inp.ki.wScan = scan;
    inp.ki.dwFlags = KEYEVENTF_SCANCODE | ext | (pressed ? 0 : KEYEVENTF_KEYUP);
    SendInput(1, &inp, sizeof(INPUT));
}

} // extern "C"

// ============================================================================
// 5. WASAPI System Loopback Audio -> 48 kHz Stereo Opus (`libopus`)
// ============================================================================

using OpusPacketCb = void (*)(void* user_data, uint64_t pts_us, const uint8_t* data, int len);

struct KagamiWinAudio {
    std::atomic<bool> stop{false};
    HANDLE thread_handle = nullptr;
    OpusPacketCb cb = nullptr;
    void* user_data = nullptr;
};

static const CLSID CLSID_MMDeviceEnumerator_Val = {
    0xBCDE0395, 0xE52F, 0x467C, {0x8E, 0x3D, 0xC4, 0x57, 0x92, 0x91, 0x69, 0x2E}
};
static const IID IID_IMMDeviceEnumerator_Val = {
    0xA95664D2, 0x9614, 0x4F35, {0xA7, 0x46, 0xDE, 0x8D, 0xB6, 0x36, 0x17, 0xE6}
};
static const IID IID_IAudioClient_Val = {
    0x1CB9AD4C, 0xDBFA, 0x4C32, {0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2}
};
static const IID IID_IAudioCaptureClient_Val = {
    0xC8ADBD64, 0xE71E, 0x48A0, {0xA4, 0xDE, 0x18, 0x5C, 0x39, 0x5C, 0xD3, 0x17}
};

static void run_wasapi_opus_loop(KagamiWinAudio* aud) {
    if (!ff7::ensure_loaded() || !ff7::g_api.swr_alloc_set_opts2 || !ff7::g_api.swr_convert) {
        return;
    }

    HRESULT hr_com = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    bool com_init = SUCCEEDED(hr_com);

    IMMDeviceEnumerator* enumerator = nullptr;
    IMMDevice* device = nullptr;
    IAudioClient* client = nullptr;
    IAudioCaptureClient* capture = nullptr;
    WAVEFORMATEX* mix_fmt = nullptr;

    void* opus_ctx = nullptr;
    void* opus_frame = nullptr;
    void* opus_pkt = nullptr;
    void* swr = nullptr;

    do {
        if (FAILED(CoCreateInstance(
                CLSID_MMDeviceEnumerator_Val, nullptr, CLSCTX_ALL,
                IID_IMMDeviceEnumerator_Val, reinterpret_cast<void**>(&enumerator))))
            break;
        if (FAILED(enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device))) break;
        if (FAILED(device->Activate(IID_IAudioClient_Val, CLSCTX_ALL, nullptr, reinterpret_cast<void**>(&client))))
            break;
        if (FAILED(client->GetMixFormat(&mix_fmt)) || !mix_fmt) break;

        // 20 ms buffer in 100-ns units
        REFERENCE_TIME hns_dur = 200000;
        if (FAILED(client->Initialize(
                AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK,
                hns_dur, 0, mix_fmt, nullptr)))
            break;
        if (FAILED(client->GetService(IID_IAudioCaptureClient_Val, reinterpret_cast<void**>(&capture))))
            break;

        void* opus_codec = ff7::g_api.avcodec_find_encoder_by_name("libopus");
        if (!opus_codec) break;
        opus_ctx = ff7::g_api.avcodec_alloc_context3(opus_codec);
        if (!opus_ctx) break;

        ff7::AVChannelLayout out_ch = {ff7::AV_CHANNEL_ORDER_NATIVE, 2, ff7::AV_CH_LAYOUT_STEREO, nullptr};
        ff7::field<int>(opus_ctx, ff7::CTX_SAMPLE_RATE) = 48000;
        ff7::field<int>(opus_ctx, ff7::CTX_SAMPLE_FMT) = ff7::AV_SAMPLE_FMT_FLT;
        ff7::field<ff7::AVChannelLayout>(opus_ctx, ff7::CTX_CH_LAYOUT) = out_ch;
        ff7::field<int64_t>(opus_ctx, ff7::CTX_BIT_RATE) = 128000;
        ff7::field<ff7::AVRational>(opus_ctx, ff7::CTX_TIME_BASE) = {1, 48000};

        void* opts = nullptr;
        ff7::g_api.av_dict_set(&opts, "application", "lowdelay", 0);
        ff7::g_api.av_dict_set(&opts, "frame_duration", "20", 0);
        int orc = ff7::g_api.avcodec_open2(opus_ctx, opus_codec, &opts);
        ff7::g_api.av_dict_free(&opts);
        if (orc < 0) break;

        int in_ch_count = std::max<int>(mix_fmt->nChannels, 1);
        uint64_t in_mask = (in_ch_count == 1) ? 0x4ULL : ff7::AV_CH_LAYOUT_STEREO;
        if (in_ch_count > 2) in_mask = (1ULL << std::min(in_ch_count, 8)) - 1ULL;
        ff7::AVChannelLayout in_ch = {ff7::AV_CHANNEL_ORDER_NATIVE, in_ch_count, in_mask, nullptr};
        int in_sfmt = (mix_fmt->wBitsPerSample == 16) ? ff7::AV_SAMPLE_FMT_S16 : ff7::AV_SAMPLE_FMT_FLT;

        if (ff7::g_api.swr_alloc_set_opts2(
                &swr, &out_ch, ff7::AV_SAMPLE_FMT_FLT, 48000,
                &in_ch, in_sfmt, static_cast<int>(mix_fmt->nSamplesPerSec), 0, nullptr) < 0
            || ff7::g_api.swr_init(swr) < 0)
            break;

        opus_frame = ff7::g_api.av_frame_alloc();
        opus_pkt = ff7::g_api.av_packet_alloc();
        if (!opus_frame || !opus_pkt) break;

        constexpr int kFrameSamples = 960; // 20 ms @ 48 kHz
        ff7::field<int>(opus_frame, ff7::FRM_NB_SAMPLES) = kFrameSamples;
        ff7::field<int>(opus_frame, ff7::FRM_FORMAT) = ff7::AV_SAMPLE_FMT_FLT;
        ff7::field<int>(opus_frame, ff7::FRM_SAMPLE_RATE) = 48000;
        ff7::field<ff7::AVChannelLayout>(opus_frame, ff7::FRM_CH_LAYOUT) = out_ch;
        if (ff7::g_api.av_frame_get_buffer(opus_frame, 0) < 0) break;

        if (FAILED(client->Start())) break;

        std::vector<float> fifo;
        fifo.reserve(kFrameSamples * 8);
        std::vector<float> conv_buf(4096 * 2);
        int64_t sample_pts = 0;

        while (!aud->stop.load(std::memory_order_relaxed)) {
            UINT32 pkt_frames = 0;
            if (FAILED(capture->GetNextPacketSize(&pkt_frames))) break;
            if (pkt_frames == 0) {
                Sleep(5);
                continue;
            }
            while (pkt_frames > 0 && !aud->stop.load(std::memory_order_relaxed)) {
                BYTE* data = nullptr;
                UINT32 num_frames = 0;
                DWORD flags = 0;
                if (FAILED(capture->GetBuffer(&data, &num_frames, &flags, nullptr, nullptr))) break;

                if (flags & AUDCLNT_BUFFERFLAGS_SILENT) {
                    int out_est = static_cast<int>((static_cast<int64_t>(num_frames) * 48000) / std::max<DWORD>(mix_fmt->nSamplesPerSec, 1));
                    fifo.insert(fifo.end(), static_cast<size_t>(out_est) * 2, 0.0f);
                } else if (data && num_frames > 0) {
                    int max_out = static_cast<int>(num_frames * 2 + 64);
                    if (conv_buf.size() < static_cast<size_t>(max_out) * 2) {
                        conv_buf.resize(static_cast<size_t>(max_out) * 2);
                    }
                    uint8_t* out_planes[1] = {reinterpret_cast<uint8_t*>(conv_buf.data())};
                    const uint8_t* in_planes[1] = {data};
                    int got = ff7::g_api.swr_convert(swr, out_planes, max_out, in_planes, static_cast<int>(num_frames));
                    if (got > 0) {
                        fifo.insert(fifo.end(), conv_buf.begin(), conv_buf.begin() + static_cast<size_t>(got) * 2);
                    }
                }
                capture->ReleaseBuffer(num_frames);

                while (fifo.size() >= static_cast<size_t>(kFrameSamples) * 2) {
                    if (ff7::g_api.av_frame_make_writable(opus_frame) == 0) {
                        auto** fdata = &ff7::field<uint8_t*>(opus_frame, ff7::FRM_DATA);
                        std::memcpy(fdata[0], fifo.data(), static_cast<size_t>(kFrameSamples) * 2 * sizeof(float));
                        ff7::field<int64_t>(opus_frame, ff7::FRM_PTS) = sample_pts;
                        sample_pts += kFrameSamples;

                        if (ff7::g_api.avcodec_send_frame(opus_ctx, opus_frame) == 0) {
                            ff7::g_api.av_packet_unref(opus_pkt);
                            if (ff7::g_api.avcodec_receive_packet(opus_ctx, opus_pkt) == 0) {
                                int sz = ff7::field<int>(opus_pkt, ff7::PKT_SIZE);
                                uint8_t* p = ff7::field<uint8_t*>(opus_pkt, ff7::PKT_DATA);
                                if (sz > 0 && p && aud->cb) {
                                    uint64_t pts_us = static_cast<uint64_t>(sample_pts) * 1000000ULL / 48000ULL;
                                    aud->cb(aud->user_data, pts_us, p, sz);
                                }
                                ff7::g_api.av_packet_unref(opus_pkt);
                            }
                        }
                    }
                    fifo.erase(fifo.begin(), fifo.begin() + static_cast<size_t>(kFrameSamples) * 2);
                }

                if (FAILED(capture->GetNextPacketSize(&pkt_frames))) break;
            }
        }
        client->Stop();
    } while (false);

    if (swr) ff7::g_api.swr_free(&swr);
    if (opus_frame) ff7::g_api.av_frame_free(&opus_frame);
    if (opus_pkt) ff7::g_api.av_packet_free(&opus_pkt);
    if (opus_ctx) ff7::g_api.avcodec_free_context(&opus_ctx);
    if (mix_fmt) CoTaskMemFree(mix_fmt);
    if (capture) capture->Release();
    if (client) client->Release();
    if (device) device->Release();
    if (enumerator) enumerator->Release();
    if (com_init) CoUninitialize();
}

static DWORD WINAPI wasapi_thread_entry(LPVOID param) {
    run_wasapi_opus_loop(static_cast<KagamiWinAudio*>(param));
    return 0;
}

extern "C" {

KagamiWinAudio* kagami_win_audio_start(OpusPacketCb cb, void* user_data) {
    if (!ff7::ensure_loaded()) return nullptr;
    auto* aud = new KagamiWinAudio();
    aud->cb = cb;
    aud->user_data = user_data;
    aud->thread_handle = CreateThread(nullptr, 0, wasapi_thread_entry, aud, 0, nullptr);
    if (!aud->thread_handle) {
        delete aud;
        return nullptr;
    }
    return aud;
}

void kagami_win_audio_stop(KagamiWinAudio* aud) {
    if (!aud) return;
    aud->stop.store(true, std::memory_order_relaxed);
    if (aud->thread_handle) {
        WaitForSingleObject(aud->thread_handle, 3000);
        CloseHandle(aud->thread_handle);
        aud->thread_handle = nullptr;
    }
    delete aud;
}

// ============================================================================
// 6. Native Win32 UTF-8 <-> UTF-16 Clipboard Bridge
// ============================================================================

int kagami_win_clipboard_read(char* out_utf8, int cap) {
    if (!out_utf8 || cap <= 1) return 0;
    if (!IsClipboardFormatAvailable(CF_UNICODETEXT)) return 0;
    if (!OpenClipboard(nullptr)) return 0;
    int written = 0;
    HANDLE h = GetClipboardData(CF_UNICODETEXT);
    if (h) {
        const wchar_t* wstr = static_cast<const wchar_t*>(GlobalLock(h));
        if (wstr) {
            int n = WideCharToMultiByte(CP_UTF8, 0, wstr, -1, out_utf8, cap, nullptr, nullptr);
            if (n > 1) written = n - 1;
            GlobalUnlock(h);
        }
    }
    CloseClipboard();
    return written;
}

int kagami_win_clipboard_write(const char* utf8, int len) {
    if (!utf8 || len <= 0) return 0;
    int wlen = MultiByteToWideChar(CP_UTF8, 0, utf8, len, nullptr, 0);
    if (wlen <= 0) return 0;
    HGLOBAL hmem = GlobalAlloc(GMEM_MOVEABLE, static_cast<size_t>(wlen + 1) * sizeof(wchar_t));
    if (!hmem) return 0;
    wchar_t* dst = static_cast<wchar_t*>(GlobalLock(hmem));
    if (!dst) {
        GlobalFree(hmem);
        return 0;
    }
    MultiByteToWideChar(CP_UTF8, 0, utf8, len, dst, wlen);
    dst[wlen] = L'\0';
    GlobalUnlock(hmem);

    if (!OpenClipboard(nullptr)) {
        GlobalFree(hmem);
        return 0;
    }
    EmptyClipboard();
    if (!SetClipboardData(CF_UNICODETEXT, hmem)) {
        GlobalFree(hmem);
        CloseClipboard();
        return 0;
    }
    CloseClipboard();
    return 1;
}

} // extern "C"
