#include "bridge.h"
#include <limits.h>
#include <png.h>

// Write straight BGRA into a shared Metal buffer. The shader applies alpha once.
int decode_overlay(const void *bytes, size_t length, CVPixelBufferRef pixels) {
    png_image image = { .version = PNG_IMAGE_VERSION };
    int ok = 0;
    if (!png_image_begin_read_from_memory(&image, bytes, length)) goto done;
    if (image.width != CVPixelBufferGetWidth(pixels) ||
        image.height != CVPixelBufferGetHeight(pixels) ||
        CVPixelBufferGetBytesPerRow(pixels) > INT_MAX ||
        CVPixelBufferLockBaseAddress(pixels, 0) != kCVReturnSuccess) goto done;
    image.format = PNG_FORMAT_BGRA;
    ok = png_image_finish_read(&image, NULL, CVPixelBufferGetBaseAddress(pixels),
                               (int)CVPixelBufferGetBytesPerRow(pixels), NULL);
    CVPixelBufferUnlockBaseAddress(pixels, 0);
done:
    png_image_free(&image);
    return ok;
}
