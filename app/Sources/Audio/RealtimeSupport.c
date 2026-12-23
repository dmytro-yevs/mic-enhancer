#include "RealtimeSupport.h"
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include <pthread.h>

int me_thread_set_realtime(double period_ms, double computation_ms, double constraint_ms) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    double ticks_per_ms = 1e6 * (double)tb.denom / (double)tb.numer;
    thread_time_constraint_policy_data_t policy = {
        .period = (uint32_t)(period_ms * ticks_per_ms),
        .computation = (uint32_t)(computation_ms * ticks_per_ms),
        .constraint = (uint32_t)(constraint_ms * ticks_per_ms),
        .preemptible = 1,
    };
    kern_return_t kr = thread_policy_set(pthread_mach_thread_np(pthread_self()),
                                         THREAD_TIME_CONSTRAINT_POLICY,
                                         (thread_policy_t)&policy,
                                         THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    return kr == KERN_SUCCESS ? 0 : (int)kr;
}
