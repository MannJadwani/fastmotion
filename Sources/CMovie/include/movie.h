#include <CoreVideo/CoreVideo.h>
typedef struct Movie Movie;
Movie *movie_open(const char *path, int width, int height, int fps, int bitrate, int threads);
int movie_push(Movie *m, CVPixelBufferRef pixels, int64_t index);
int movie_finish(Movie *m);
void movie_free(Movie *m);
int movie_has_jpeg(void);
unsigned char *movie_jpeg(CVPixelBufferRef pixels, unsigned long *size);
void movie_free_jpeg(unsigned char *data);
