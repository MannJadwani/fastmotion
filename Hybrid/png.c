#include "bridge.h"
#include <limits.h>
#include <string.h>
#include <arpa/inet.h>
#include <png.h>
#include <stdlib.h>
#include <zlib.h>
#if defined(__aarch64__)
#include <arm_neon.h>

static uint32_t network_int(const unsigned char *p) {
    uint32_t v;
    memcpy(&v, p, 4);
    return ntohl(v);
}

// Only accept Chromium's 8-bit RGBA, non-interlaced, Up-filtered PNGs.
// libpng has already validated the header. Other PNG layouts use libpng.
static int decode_up(const unsigned char *src, size_t size, unsigned char *base,
                     size_t stride, size_t width, size_t height, int cropped) {
    if (size < (cropped ? 66 : 45) || memcmp(src+24, "\x08\x06\0\0\0", 5)) return 0;
    size_t pos = cropped ? 54 : 33, n = 0, row = 1 + width*4;
    if (height > (SIZE_MAX-1)/row || row*height > UINT_MAX) return 0;
    unsigned char *z = malloc(size), *data = NULL;
    int ok = 0;
    if (!z) return 0;
    while (size-pos >= 12 && !memcmp(src+pos+4, "IDAT", 4)) {
        size_t len = network_int(src+pos);
        if (len > size-pos-12 || len > UINT_MAX-4 ||
            crc32(0,src+pos+4,len+4) != network_int(src+pos+8+len)) goto done;
        memcpy(z+n, src+pos+8, len);
        pos += len+12;
        n += len;
    }
    if (size-pos != 12 || memcmp(src+pos,"\0\0\0\0IEND\xae\x42\x60\x82",12) ||
        n < 7 || z[0]!=0x78 || (z[1]&32) || (256*z[0]+z[1])%31) goto done;
    size_t total = row*height;
    data = malloc(total);
    uLongf written=total;
    if (!data || uncompress(data,&written,z,n)!=Z_OK || written!=total) goto done;
    // Adding the prior row recovers the original channels modulo 256.
    // Permute RGBA to BGRA before addition so the output doubles as history.
    for (size_t j = 0; j < height; j++) {
        const unsigned char *in=data+j*row;
        if (*in++ != 2) goto done;
        unsigned char *out=base+j*stride;
        size_t i=0;
        const uint8x16_t swap={2,1,0,3,6,5,4,7,10,9,8,11,14,13,12,15};
        for (; i+16<=row-1; i+=16) {
            uint8x16_t pix=vqtbl1q_u8(vld1q_u8(in+i),swap);
            if (j) pix=vaddq_u8(pix,vld1q_u8(out-stride+i));
            vst1q_u8(out+i,pix);
        }
        for (; i<row-1; i++) {
            size_t k=(i&1)?i:i^2;
            out[i]=in[k]+(j?(out-stride)[i]:0);
        }
    }
    ok=1;
done:
    free(data);
    free(z);
    return ok;
}

#endif

// Write straight BGRA into a shared Metal buffer. The shader applies alpha once.
int decode_overlay(const void *bytes, size_t length, CVPixelBufferRef pixels) {
    png_image image = { .version = PNG_IMAGE_VERSION };
    int ok = 0;
    if (!png_image_begin_read_from_memory(&image, bytes, length)) goto done;
    size_t w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels);
    uint32_t x = 0, y = 0;
    const unsigned char *src = bytes;
    // Accept a smaller image only with our explicit pixel offset after IHDR.
    int cropped = length >= 54 && !memcmp(src + 33, "\0\0\0\x09oFFs", 8) && src[49] == 0;
    if (cropped) {
        memcpy(&x, src + 41, 4);
        memcpy(&y, src + 45, 4);
        x = ntohl(x);
        y = ntohl(y);
    }
    if ((!cropped && (image.width != w || image.height != h)) ||
        x >= w || y >= h || image.width > w - x || image.height > h - y ||
        CVPixelBufferGetBytesPerRow(pixels) > INT_MAX ||
        CVPixelBufferLockBaseAddress(pixels, 0) != kCVReturnSuccess) goto done;
    image.format = PNG_FORMAT_BGRA;
    unsigned char *base = CVPixelBufferGetBaseAddress(pixels);
    size_t stride = CVPixelBufferGetBytesPerRow(pixels);
    if (cropped) memset(base, 0, stride * h);
#if defined(__aarch64__)
    const char *mode = getenv("FM_PNG_UP");
    if (mode && !strcmp(mode, "1")) {
        ok = decode_up(src, length, base + stride * y + 4 * x, stride, image.width, image.height, cropped);
    }
#endif
    if (!ok) {
        ok = png_image_finish_read(&image, NULL, base + stride * y + 4 * x, (int)stride, NULL);
    }
    CVPixelBufferUnlockBaseAddress(pixels, 0);
done:
    png_image_free(&image);
    return ok;
}
