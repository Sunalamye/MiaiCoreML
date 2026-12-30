#pragma once
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct MiaiProjector MiaiProjector;
MiaiProjector *miai_create(int32_t players, int32_t seat, int32_t east_only, const char *profile);
void miai_destroy(MiaiProjector *p);
// Returns 0 for an event with no frame, 1 for a frame, -1 for invalid input.
// choices is borrowed until the next call. Discard the projector on failure.
int miai_project(MiaiProjector *p, const char *event, int16_t *cells, size_t cell_count,
                 uint8_t *mask, size_t action_count, const char **choices);
#ifdef __cplusplus
}
#endif
