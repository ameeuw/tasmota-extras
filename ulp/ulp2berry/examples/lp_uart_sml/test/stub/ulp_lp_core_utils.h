/* host test stub */
#pragma once
extern unsigned host_wakeups;
static inline void ulp_lp_core_wakeup_main_processor(void) { host_wakeups++; }
