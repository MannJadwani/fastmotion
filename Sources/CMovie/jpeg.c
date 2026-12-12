#include "movie.h"
#include <stdlib.h>
#ifdef FM_TURBOJPEG
#include <turbojpeg.h>
#endif

int movie_has_jpeg(void) {
#ifdef FM_TURBOJPEG
    return 1;
#else
    return 0;
#endif
}

// Core Image writes premultiplied BGRA, equivalent to painting over black.
// The screenshot path uses JPEG quality 80 with 4:2:0 chroma sampling.
unsigned char *movie_jpeg(CVPixelBufferRef pixels, unsigned long *size) {
#ifdef FM_TURBOJPEG
    if (CVPixelBufferGetPixelFormatType(pixels) != kCVPixelFormatType_32BGRA ||
        CVPixelBufferLockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return NULL;
    unsigned char *data = NULL;
    tjhandle h = tjInitCompress();
    int status = h ? tjCompress2(h, CVPixelBufferGetBaseAddress(pixels),
        (int)CVPixelBufferGetWidth(pixels), (int)CVPixelBufferGetBytesPerRow(pixels),
        (int)CVPixelBufferGetHeight(pixels), TJPF_BGRA, &data, size,
        TJSAMP_420, 80, TJFLAG_ACCURATEDCT) : -1;
    if (h) tjDestroy(h);
    CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
    if (status == 0) return data;
    if (data) tjFree(data);
#endif
    return NULL;
}

void movie_free_jpeg(unsigned char *data) {
#ifdef FM_TURBOJPEG
    tjFree(data);
#endif
}
