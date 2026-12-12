#include "movie.h"
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/opt.h>
#include <stdlib.h>
#include <string.h>

struct Movie {
    AVFormatContext *output;
    AVStream *stream;
    AVCodecContext *codec;
    AVPacket *packet;
};

void movie_free(Movie *m) {
    if (!m) return;
    av_packet_free(&m->packet);
    avcodec_free_context(&m->codec);
    if (m->output) {
        avio_closep(&m->output->pb);
        avformat_free_context(m->output);
    }
    free(m);
}

Movie *movie_open(const char *path, int width, int height, int fps, int bitrate, int threads) {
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
    c->pix_fmt = AV_PIX_FMT_NV12;
    c->color_range = AVCOL_RANGE_MPEG;
    c->colorspace = AVCOL_SPC_BT709;
    c->color_primaries = AVCOL_PRI_BT709;
    c->color_trc = AVCOL_TRC_BT709;
    c->gop_size = fps * 8;
    c->bit_rate = bitrate;
    // The fast path skips B-frame lookahead and uses CAVLC entropy coding.
    // The classic path retains the original x264 preset and thread count.
    const char *mode = getenv("FASTMOTION_X264");
    int classic = mode && strcmp(mode, "classic") == 0;
    c->thread_count = classic ? 6 : threads;
    c->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    if (av_opt_set(c->priv_data, "preset", "superfast", 0) < 0 ||
        (!classic && av_opt_set(c->priv_data, "x264-params", "bframes=0:cabac=0", 0) < 0) ||
        avcodec_open2(c, x264, NULL) < 0) goto error;
    m->stream->time_base = c->time_base;
    m->stream->avg_frame_rate = c->framerate;
    if (avcodec_parameters_from_context(m->stream->codecpar, c) < 0 ||
        avio_open(&m->output->pb, path, AVIO_FLAG_WRITE) < 0 ||
        avformat_write_header(m->output, NULL) < 0) goto error;
    return m;
error:
    movie_free(m);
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

int movie_push(Movie *m, CVPixelBufferRef pixels, int64_t index) {
    if (CVPixelBufferGetPixelFormatType(pixels) != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
        CVPixelBufferGetPlaneCount(pixels) != 2) return AVERROR(EINVAL);
    AVFrame *f = av_frame_alloc();
    if (!f) return AVERROR(ENOMEM);
    int result = AVERROR(EIO);
    f->pts = index;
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
    result = write_frame(m, f);
done:
    av_frame_free(&f);
    return result;
}

int movie_finish(Movie *m) {
    int result = write_frame(m, NULL);
    if (result >= 0) result = av_write_trailer(m->output);
    int closed = avio_closep(&m->output->pb);
    return result < 0 ? result : closed;
}
