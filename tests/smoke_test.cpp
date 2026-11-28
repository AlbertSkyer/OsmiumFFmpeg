#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/channel_layout.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libavutil/version.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
}

namespace {

int g_Failures = 0;

void Check(bool cond, const char* msg) {
    if (!cond) {
        std::fprintf(stderr, "[FAIL] %s\n", msg);
        ++g_Failures;
    } else {
        std::printf("[PASS] %s\n", msg);
    }
}

void CheckEncoder(const char* name) {
    const AVCodec* enc = avcodec_find_encoder_by_name(name);
    char buf[128];
    std::snprintf(buf, sizeof(buf), "Encoder present: %s", name);
    Check(enc != nullptr, buf);
}

void CheckEncoderOption(const char* encoderName, const char* optName) {
    const AVCodec* enc = avcodec_find_encoder_by_name(encoderName);
    bool found = false;
    if (enc && enc->priv_class) {
        const AVClass* privClass = enc->priv_class;
        found = (av_opt_find(const_cast<void*>(static_cast<const void*>(&privClass)),
                             optName, nullptr, 0, AV_OPT_SEARCH_FAKE_OBJ) != nullptr);
    }
    char buf[160];
    std::snprintf(buf, sizeof(buf), "Encoder option %s:%s", encoderName, optName);
    Check(found, buf);
}

bool DecoderHasD3D11VA(const AVCodec* dec) {
    if (!dec) return false;
    for (int i = 0;; ++i) {
        const AVCodecHWConfig* cfg = avcodec_get_hw_config(dec, i);
        if (!cfg) break;
        if (cfg->device_type == AV_HWDEVICE_TYPE_D3D11VA &&
            (cfg->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX)) {
            return true;
        }
    }
    return false;
}

bool TestEncodeDecodeRoundtrip(const char* encoderName, const char* decoderName, AVPixelFormat pixFmt) {
    const AVCodec* enc = avcodec_find_encoder_by_name(encoderName);
    const AVCodec* dec = avcodec_find_decoder_by_name(decoderName);
    if (!enc || !dec) return false;

    AVCodecContext* encCtx = avcodec_alloc_context3(enc);
    AVCodecContext* decCtx = avcodec_alloc_context3(dec);
    if (!encCtx || !decCtx) {
        avcodec_free_context(&encCtx);
        avcodec_free_context(&decCtx);
        return false;
    }

    encCtx->width = 320;
    encCtx->height = 180;
    encCtx->pix_fmt = pixFmt;
    encCtx->time_base = AVRational{1, 30};
    encCtx->framerate = AVRational{30, 1};
    encCtx->bit_rate = 500000;
    encCtx->gop_size = 30;
    encCtx->max_b_frames = 0;

    if (std::strcmp(encoderName, "libsvtav1") == 0) {
        av_opt_set_int(encCtx->priv_data, "preset", 11, 0);
    }

    bool ok = false;
    AVFrame* src = av_frame_alloc();
    AVFrame* dst = av_frame_alloc();
    AVPacket* pkt = av_packet_alloc();

    if (avcodec_open2(encCtx, enc, nullptr) >= 0 && avcodec_open2(decCtx, dec, nullptr) >= 0 && src && dst && pkt) {
        src->format = pixFmt;
        src->width = 320;
        src->height = 180;
        if (av_frame_get_buffer(src, 32) >= 0) {
            bool gotPacket = false;
            bool gotFrame = false;
            for (int f = 0; f < 8 && !gotFrame; ++f) {
                av_frame_make_writable(src);
                std::memset(src->data[0], static_cast<int>(40 + f * 10),
                            static_cast<size_t>(src->linesize[0]) * src->height);
                std::memset(src->data[1], 128, static_cast<size_t>(src->linesize[1]) * (src->height / 2));
                if (src->data[2]) {
                    std::memset(src->data[2], 128, static_cast<size_t>(src->linesize[2]) * (src->height / 2));
                }
                src->pts = f;

                if (avcodec_send_frame(encCtx, src) >= 0) {
                    while (avcodec_receive_packet(encCtx, pkt) >= 0) {
                        gotPacket = true;
                        if (avcodec_send_packet(decCtx, pkt) >= 0) {
                            if (avcodec_receive_frame(decCtx, dst) >= 0) {
                                gotFrame = (dst->width == 320 && dst->height == 180);
                            }
                        }
                        av_packet_unref(pkt);
                    }
                }
            }
            if (!gotFrame) {
                avcodec_send_frame(encCtx, nullptr);
                while (avcodec_receive_packet(encCtx, pkt) >= 0) {
                    gotPacket = true;
                    if (avcodec_send_packet(decCtx, pkt) >= 0) {
                        if (avcodec_receive_frame(decCtx, dst) >= 0) {
                            gotFrame = (dst->width == 320 && dst->height == 180);
                        }
                    }
                    av_packet_unref(pkt);
                }
            }
            if (gotPacket && !gotFrame) {
                avcodec_send_packet(decCtx, nullptr);
                if (avcodec_receive_frame(decCtx, dst) >= 0) {
                    gotFrame = (dst->width == 320 && dst->height == 180);
                }
            }
            ok = gotPacket && gotFrame;
        }
    }

    av_packet_free(&pkt);
    av_frame_free(&dst);
    av_frame_free(&src);
    avcodec_free_context(&decCtx);
    avcodec_free_context(&encCtx);
    return ok;
}

bool TestSwScale() {
    SwsContext* ctx = sws_getContext(
        320, 180, AV_PIX_FMT_BGRA,
        320, 180, AV_PIX_FMT_NV12,
        SWS_POINT, nullptr, nullptr, nullptr);
    if (!ctx) return false;

    const int* coeff = sws_getCoefficients(SWS_CS_ITU709);
    sws_setColorspaceDetails(ctx, coeff, 1, coeff, 0, 0, 1 << 16, 1 << 16);

    std::vector<uint8_t> srcBuf(320 * 180 * 4, 0x80);
    std::vector<uint8_t> dstY(320 * 180, 0);
    std::vector<uint8_t> dstUV(320 * 90, 0);

    const uint8_t* srcSlices[4] = {srcBuf.data(), nullptr, nullptr, nullptr};
    int srcLines[4] = {320 * 4, 0, 0, 0};
    uint8_t* dstSlices[4] = {dstY.data(), dstUV.data(), nullptr, nullptr};
    int dstLines[4] = {320, 320, 0, 0};

    int h = sws_scale(ctx, srcSlices, srcLines, 0, 180, dstSlices, dstLines);
    sws_freeContext(ctx);
    return h == 180;
}

bool TestSwResample() {
    SwrContext* swr = nullptr;
    AVChannelLayout outLayout = AV_CHANNEL_LAYOUT_STEREO;
    AVChannelLayout inLayout = AV_CHANNEL_LAYOUT_STEREO;
    if (swr_alloc_set_opts2(&swr, &outLayout, AV_SAMPLE_FMT_FLT, 48000,
                            &inLayout, AV_SAMPLE_FMT_S16, 44100, 0, nullptr) < 0 || !swr) {
        return false;
    }
    if (swr_init(swr) < 0) {
        swr_free(&swr);
        return false;
    }

    constexpr int inSamples = 441;
    std::vector<int16_t> inBuf(inSamples * 2, 1024);
    int maxOut = swr_get_out_samples(swr, inSamples) + 32;
    std::vector<float> outBuf(static_cast<size_t>(maxOut) * 2, 0.0f);

    const uint8_t* inPtr[1] = {reinterpret_cast<const uint8_t*>(inBuf.data())};
    uint8_t* outPtr[1] = {reinterpret_cast<uint8_t*>(outBuf.data())};
    int converted = swr_convert(swr, outPtr, maxOut, inPtr, inSamples);
    swr_free(&swr);
    return converted > 0;
}

}  // namespace

int main() {
    std::printf("FFmpeg runtime versions: avcodec=%u.%u.%u avutil=%u.%u.%u swscale=%u.%u.%u swresample=%u.%u.%u\n",
                AV_VERSION_MAJOR(avcodec_version()), AV_VERSION_MINOR(avcodec_version()), AV_VERSION_MICRO(avcodec_version()),
                AV_VERSION_MAJOR(avutil_version()), AV_VERSION_MINOR(avutil_version()), AV_VERSION_MICRO(avutil_version()),
                AV_VERSION_MAJOR(swscale_version()), AV_VERSION_MINOR(swscale_version()), AV_VERSION_MICRO(swscale_version()),
                AV_VERSION_MAJOR(swresample_version()), AV_VERSION_MINOR(swresample_version()), AV_VERSION_MICRO(swresample_version()));
    std::printf("License: %s\n", avcodec_license());

    Check(AV_VERSION_MAJOR(avcodec_version()) == 62, "avcodec major ABI == 62");
    Check(AV_VERSION_MAJOR(avutil_version()) == 60, "avutil major ABI == 60");
    Check(AV_VERSION_MAJOR(swscale_version()) == 9, "swscale major ABI == 9");
    Check(AV_VERSION_MAJOR(swresample_version()) == 6, "swresample major ABI == 6");
    Check(std::strncmp(avcodec_license(), "LGPL", 4) == 0, "License is LGPL (non-GPL)");

    // Required hardware & software encoders
    const char* encoders[] = {
        "h264_nvenc", "hevc_nvenc", "av1_nvenc",
        "h264_amf",   "hevc_amf",   "av1_amf",
        "h264_qsv",   "hevc_qsv",   "av1_qsv",
        "h264_mf",    "hevc_mf",    "av1_mf",
        "libopenh264", "libsvtav1"
    };
    for (const char* name : encoders) {
        CheckEncoder(name);
    }

    // Critical encoder options relied upon by Osmium
    CheckEncoderOption("h264_nvenc", "forced-idr");
    CheckEncoderOption("hevc_nvenc", "forced-idr");
    CheckEncoderOption("av1_nvenc", "forced-idr");
    CheckEncoderOption("h264_amf", "forced_idr");
    CheckEncoderOption("hevc_amf", "forced_idr");
    CheckEncoderOption("av1_amf", "forced_idr");
    CheckEncoderOption("h264_qsv", "forced_idr");
    CheckEncoderOption("hevc_qsv", "forced_idr");

    // Required decoders + D3D11VA hwaccels
    const AVCodec* h264Dec = avcodec_find_decoder(AV_CODEC_ID_H264);
    const AVCodec* hevcDec = avcodec_find_decoder(AV_CODEC_ID_HEVC);
    const AVCodec* av1Dec = avcodec_find_decoder_by_name("av1");
    const AVCodec* dav1dDec = avcodec_find_decoder_by_name("libdav1d");

    Check(h264Dec != nullptr, "Decoder present: h264");
    Check(hevcDec != nullptr, "Decoder present: hevc");
    Check(av1Dec != nullptr, "Decoder present: av1");
    Check(dav1dDec != nullptr, "Decoder present: libdav1d");

    Check(DecoderHasD3D11VA(h264Dec), "HWAccel present: h264 D3D11VA");
    Check(DecoderHasD3D11VA(hevcDec), "HWAccel present: hevc D3D11VA");
    Check(DecoderHasD3D11VA(av1Dec), "HWAccel present: av1 D3D11VA");

    Check(av_hwdevice_find_type_by_name("d3d11va") == AV_HWDEVICE_TYPE_D3D11VA, "HWDevice present: d3d11va");
    Check(av_hwdevice_find_type_by_name("dxva2") == AV_HWDEVICE_TYPE_DXVA2, "HWDevice present: dxva2");

    // Functional software encode/decode + swscale + swresample checks
    Check(TestEncodeDecodeRoundtrip("libopenh264", "h264", AV_PIX_FMT_YUV420P),
          "Roundtrip encode/decode: libopenh264 -> h264");
    Check(TestEncodeDecodeRoundtrip("libsvtav1", "libdav1d", AV_PIX_FMT_YUV420P),
          "Roundtrip encode/decode: libsvtav1 -> libdav1d");
    Check(TestSwScale(), "swscale BGRA -> NV12 conversion");
    Check(TestSwResample(), "swresample S16 44.1kHz -> FLT 48kHz conversion");

    if (g_Failures > 0) {
        std::fprintf(stderr, "\nSmoke test FAILED with %d error(s).\n", g_Failures);
        return 1;
    }

    std::printf("\nAll OsmiumFFmpeg smoke tests PASSED.\n");
    return 0;
}
