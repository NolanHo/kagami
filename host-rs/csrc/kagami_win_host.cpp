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

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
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
constexpr size_t CTX_THREAD_COUNT   = 656;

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

// ============================================================================
// 3. DXGI Desktop Duplication (IDXGIOutputDuplication) + Cursor + GDI Fallback
// ============================================================================

struct KagamiWinCapturer {
    bool use_dxgi = false;
    ID3D11Device* dev = nullptr;
    ID3D11DeviceContext* ctx = nullptr;
    IDXGIOutputDuplication* dupl = nullptr;
    ID3D11Texture2D* staging = nullptr;
    int width = 1920;
    int height = 1080;

    // GDI fallback state
    HDC screen_dc = nullptr;
    HDC mem_dc = nullptr;
    HBITMAP bmp = nullptr;
    void* dib_bits = nullptr;
};

static bool init_dxgi_duplication(KagamiWinCapturer* cap) {
    if (cap->dupl) { cap->dupl->Release(); cap->dupl = nullptr; }
    if (cap->staging) { cap->staging->Release(); cap->staging = nullptr; }

    if (!cap->dev) {
        D3D_FEATURE_LEVEL fl = D3D_FEATURE_LEVEL_11_0;
        HRESULT hr = D3D11CreateDevice(
            nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
            D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            &fl, 1, D3D11_SDK_VERSION,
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
            if (SUCCEEDED(cap->dev->CreateTexture2D(&td, nullptr, &cap->staging))) {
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
    if (init_dxgi_duplication(cap)) {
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

int kagami_win_cap_grab(
    KagamiWinCapturer* cap,
    uint8_t* out_bgra,
    int buf_bytes,
    int timeout_ms,
    int* out_w,
    int* out_h,
    int* out_changed,
    int* out_cursor_visible,
    char* out_cursor_name,
    int cursor_name_cap)
{
    if (!cap || !out_bgra) return -1;
    if (out_changed) *out_changed = 0;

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
        IDXGIResource* res = nullptr;
        DXGI_OUTDUPL_FRAME_INFO info = {};
        HRESULT hr = cap->dupl->AcquireNextFrame(static_cast<UINT>(timeout_ms), &info, &res);
        if (hr == DXGI_ERROR_WAIT_TIMEOUT) {
            if (out_w) *out_w = cap->width;
            if (out_h) *out_h = cap->height;
            return 0;
        }
        if (hr == DXGI_ERROR_ACCESS_LOST) {
            init_dxgi_duplication(cap);
            return 0;
        }
        if (FAILED(hr) || !res) {
            return -2;
        }

        ID3D11Texture2D* tex = nullptr;
        if (SUCCEEDED(res->QueryInterface(__uuidof(ID3D11Texture2D), reinterpret_cast<void**>(&tex)))) {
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
                    if (out_changed) *out_changed = 1;
                }
                cap->ctx->Unmap(cap->staging, 0);
            }
            tex->Release();
        }
        res->Release();
        cap->dupl->ReleaseFrame();
        if (out_w) *out_w = cap->width;
        if (out_h) *out_h = cap->height;
        return 0;
    }

    // GDI fallback path
    if (BitBlt(cap->mem_dc, 0, 0, cap->width, cap->height, cap->screen_dc, 0, 0, SRCCOPY)) {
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
    if (cap->dupl) cap->dupl->Release();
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
