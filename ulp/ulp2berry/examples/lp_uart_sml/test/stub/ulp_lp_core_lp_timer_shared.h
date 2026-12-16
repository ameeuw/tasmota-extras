/* host test stub: the test sets the LP timer */
#pragma once
#include <stdint.h>
extern uint64_t host_ticks;
static inline uint64_t ulp_lp_core_lp_timer_get_cycle_count(void) { return host_ticks; }
