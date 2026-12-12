#include <stdint.h>
#include <stdbool.h>
typedef uintptr_t HandleID;
bool fm_run(HandleID context, uintptr_t frames, uintptr_t workers,
            HandleID (*_Nonnull produce)(HandleID, uintptr_t worker, uintptr_t index),
            bool (*_Nonnull consume)(HandleID, uintptr_t index, HandleID snapshot),
            void (*_Nonnull release)(HandleID));

// Elements use pre-order numbering before Yoga inserts anonymous boxes.
enum { FM_TIME, FM_OPACITY, FM_WIDTH, FM_HEIGHT, FM_LEFT, FM_TOP };
typedef struct {
    uintptr_t node;
    uint32_t property;
    uint32_t percent;
    double value;
} FMChange;
// A negative count means the caller must rebuild the whole scene.
intptr_t fm_diff(const uint8_t * _Nonnull before, uintptr_t old_size,
                 const uint8_t * _Nonnull after, uintptr_t new_size,
                 FMChange * _Nonnull edits, uintptr_t capacity);

typedef struct FMProgram FMProgram;
FMProgram * _Nullable fm_compile(const uint8_t * _Nonnull bytes, uintptr_t len);
bool fm_evaluate(const FMProgram * _Nonnull program, uintptr_t frame, uintptr_t fps,
                 uintptr_t duration, double * _Nonnull output, uintptr_t count);
void fm_destroy(FMProgram * _Nonnull program);
