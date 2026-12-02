/* Included only when compiling CJ2534.c for the native bridge test suite. */
#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <time.h>

static uint64_t bridge_test_time_ms;

void bridge_test_set_time_ms(uint64_t value) {
    bridge_test_time_ms = value;
}

static int bridge_test_clock_gettime(clockid_t clock_id, struct timespec *result) {
    if (clock_id != CLOCK_MONOTONIC || !bridge_test_time_ms) return clock_gettime(clock_id, result);
    result->tv_sec = (time_t)(bridge_test_time_ms / 1000);
    result->tv_nsec = (long)(bridge_test_time_ms % 1000) * 1000000L;
    return 0;
}

#define clock_gettime bridge_test_clock_gettime
