#pragma once
#include <stdint.h>

typedef struct {
    uint64_t peakBytes;
    uint64_t peakNeuralBytes;
} MiaiUsage;
#ifdef __cplusplus
extern "C" {
#endif
int miai_usage(MiaiUsage *result);
#ifdef __cplusplus
}
#endif
