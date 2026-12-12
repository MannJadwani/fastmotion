#include <stdint.h>
#include <stdbool.h>
typedef uintptr_t HandleID;
bool fm_run(HandleID context, uintptr_t frames, uintptr_t workers,
            HandleID (*_Nonnull produce)(HandleID, uintptr_t worker, uintptr_t index),
            bool (*_Nonnull consume)(HandleID, uintptr_t index, HandleID snapshot),
            void (*_Nonnull release)(HandleID));
