#include "movie.h"
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/opt.h>
#include <libswscale/swscale.h>
#include <stdlib.h>
#include <string.h>

struct Movie {
    AVFormatContext *output;
    AVStream *stream;
    AVCodecContext *codec;
    AVPacket *packet;
};

void raw_free(Movie *m) {
    if (!m) return;
    av_packet_free(&m->packet);
    avcodec_free_context(&m->codec);
    if (m->output) {
        avio_closep(&m->output->pb);
        avformat_free_context(m->output);
    }
    free(m);
}

Movie *raw_open(const char *path, int width, int height, int fps, int bitrate, int threads, int crf, const char *preset) {
    av_log_set_level(AV_LOG_WARNING);
    const AVCodec *x264 = avcodec_find_encoder_by_name("libx264");
    if (!x264 || width % 2 || height % 2) return NULL;
    Movie *m = calloc(1, sizeof(*m));
    if (!m) return NULL;
    m->codec = avcodec_alloc_context3(x264);
    m->packet = av_packet_alloc();
    if (!m->codec || !m->packet ||
        avformat_alloc_output_context2(&m->output, NULL, "mp4", path) < 0) goto error;
    m->stream = avformat_new_stream(m->output, NULL);
    if (!m->stream) goto error;
    AVCodecContext *c = m->codec;
    c->width = width;
    c->height = height;
    c->time_base = (AVRational){1, fps};
    c->framerate = (AVRational){fps, 1};
    c->pix_fmt = preset ? AV_PIX_FMT_YUV420P : AV_PIX_FMT_NV12;
    c->color_range = AVCOL_RANGE_MPEG;
    c->colorspace = AVCOL_SPC_BT709;
    c->color_primaries = AVCOL_PRI_BT709;
    c->color_trc = AVCOL_TRC_BT709;
    c->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    if (preset) {
        c->thread_count = threads;
        c->sample_aspect_ratio = (AVRational){1, 1};
        if (av_opt_set(c->priv_data, "preset", preset, 0) < 0 ||
            av_opt_set(c->priv_data, "tune", "stillimage", 0) < 0 ||
            av_opt_set_double(c->priv_data, "crf", crf, 0) < 0 ||
            avcodec_open2(c, x264, NULL) < 0) goto error;
    } else {
        c->gop_size = fps * 8;
        c->bit_rate = bitrate;
        // The fast path skips B-frame lookahead and uses CAVLC entropy coding.
        // The classic path retains the original x264 preset and thread count.
        const char *mode = getenv("FASTMOTION_X264");
        int classic = mode && strcmp(mode, "classic") == 0;
        c->thread_count = classic ? 6 : threads;
        if (av_opt_set(c->priv_data, "preset", "superfast", 0) < 0 ||
            (!classic && av_opt_set(c->priv_data, "x264-params", "bframes=0:cabac=0", 0) < 0) ||
            avcodec_open2(c, x264, NULL) < 0) goto error;
    }
    m->stream->time_base = c->time_base;
    m->stream->avg_frame_rate = c->framerate;
    if (avcodec_parameters_from_context(m->stream->codecpar, c) < 0 ||
        avio_open(&m->output->pb, path, AVIO_FLAG_WRITE) < 0 ||
        avformat_write_header(m->output, NULL) < 0) goto error;
    return m;
error:
    raw_free(m);
    return NULL;
}

static int write_frame(Movie *m, AVFrame *frame) {
    int status = avcodec_send_frame(m->codec, frame);
    if (status < 0) return status;
    while ((status = avcodec_receive_packet(m->codec, m->packet)) == 0) {
        AVPacket *packet = m->packet;
        packet->duration = 1;
        packet->stream_index = m->stream->index;
        av_packet_rescale_ts(packet, m->codec->time_base, m->stream->time_base);
        status = av_interleaved_write_frame(m->output, packet);
        av_packet_unref(packet);
        if (status < 0) return status;
    }
    return status == AVERROR_EOF || (frame && status == AVERROR(EAGAIN)) ? 0 : status;
}

// Keep each plane locked until the last FFmpeg reference is dropped.
static void release_plane(void *opaque, uint8_t *data) {
    CVPixelBufferRef pixels = opaque;
    CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(pixels);
}

AVFrame *raw_pixels(Movie *m, CVPixelBufferRef pixels) {
    if (CVPixelBufferGetPixelFormatType(pixels) != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
        CVPixelBufferGetPlaneCount(pixels) != 2 ||
        CVPixelBufferGetWidth(pixels) != m->codec->width ||
        CVPixelBufferGetHeight(pixels) != m->codec->height) return NULL;
    AVFrame *f = av_frame_alloc();
    if (!f) return NULL;
    f->format = m->codec->pix_fmt;
    f->width = m->codec->width;
    f->height = m->codec->height;
    for (int p = 0; p < 2; p++) {
        if (CVPixelBufferLockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) goto done;
        CVPixelBufferRetain(pixels);
        f->data[p] = CVPixelBufferGetBaseAddressOfPlane(pixels, p);
        f->linesize[p] = (int)CVPixelBufferGetBytesPerRowOfPlane(pixels, p);
        f->buf[p] = av_buffer_create(f->data[p], f->linesize[p] * CVPixelBufferGetHeightOfPlane(pixels, p),
                                     release_plane, pixels, AV_BUFFER_FLAG_READONLY);
        if (!f->buf[p]) {
            release_plane(pixels, NULL);
            goto done;
        }
    }
    return f;
done:
    av_frame_free(&f);
    return NULL;
}

int raw_finish(Movie *m) {
    int result = write_frame(m, NULL);
    if (result >= 0) result = av_write_trailer(m->output);
    int closed = avio_closep(&m->output->pb);
    return result < 0 ? result : closed;
}

// libx264 can keep AVBuffer references after submission. Copy a newly
// prepared picture once, then reuse those immutable planes at each PTS.
AVFrame *raw_yuv(Movie *m, const uint8_t *data) {
    AVFrame *f = av_frame_alloc();
    if (!f) return NULL;
    f->width = m->codec->width;
    f->height = m->codec->height;
    f->format = AV_PIX_FMT_YUV420P;
    if (av_frame_get_buffer(f, 32) < 0) {
        av_frame_free(&f);
        return NULL;
    }
    for (int i = 0; i < 3; ++i) {
        int w = f->width >> (i != 0), h = f->height >> (i != 0);
        for (int y = 0; y < h; ++y, data += w)
            memcpy(f->data[i] + y * f->linesize[i], data, w);
    }
    return f;
}

void raw_release(AVFrame *f) { av_frame_free(&f); }

int raw_write(Movie *m, AVFrame *f, int64_t pts) {
    f->pts = pts;
    return write_frame(m, f);
}

// One converter per Python worker. Match the original scale filter's
// full-range RGB to limited-range BT.709 chroma and luma conversion.
SwsContext *raw_scaler(int w, int h) {
    SwsContext *s = sws_getContext(w, h, AV_PIX_FMT_RGB24, w, h, AV_PIX_FMT_YUV420P,
                                  SWS_BICUBIC, NULL, NULL, NULL);
    if (!s) return NULL;
    const int *matrix = sws_getCoefficients(SWS_CS_ITU709);
    if (sws_setColorspaceDetails(s, matrix, 1, matrix, 0, 0, 1 << 16, 1 << 16) < 0) {
        sws_freeContext(s);
        return NULL;
    }
    return s;
}

int raw_convert(SwsContext *s, int w, int h, const uint8_t *src, uint8_t *dst) {
    const uint8_t *input[4] = {src};
    const int stride[4] = {w * 3};
    uint8_t *output[4] = {dst, dst + w*h, dst + w*h + w*h/4};
    const int lines[4] = {w, w/2, w/2};
    return sws_scale(s, input, stride, 0, h, output, lines);
}
