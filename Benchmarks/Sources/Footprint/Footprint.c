#include "Footprint.h"
#include <libproc.h>
#include <sys/resource.h>
#include <unistd.h>

int miai_usage(MiaiUsage *result) {
    struct rusage_info_v6 usage = {0};
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V6, (rusage_info_t *)&usage) != 0) return -1;
    result->peakBytes = usage.ri_lifetime_max_phys_footprint;
    result->peakNeuralBytes = usage.ri_lifetime_max_neural_footprint;
    return 0;
}
