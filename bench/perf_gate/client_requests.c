// Callgrind client requests for bench/bin/perf_gate.dart (dart:ffi).
//
// Built by tool/perf_gate.dart with the C compiler and Valgrind's headers
// (`cc -shared -fPIC -I<valgrind include>`). Outside Valgrind each request
// is a few instructions that do nothing.
#include <stdio.h>
#include <valgrind/callgrind.h>

// Counting starts here: the instrumentation is switched on (it is off
// from the start with --instr-atstart=no) and the counts so far zeroed.
void perf_gate_start(void) {
  CALLGRIND_START_INSTRUMENTATION;
  CALLGRIND_ZERO_STATS;
}

// Writes the counts since perf_gate_start as the dump "route-<route>",
// then switches the instrumentation off.
void perf_gate_stop(int route) {
  char name[32];
  snprintf(name, sizeof name, "route-%d", route);
  CALLGRIND_DUMP_STATS_AT(name);
  CALLGRIND_STOP_INSTRUMENTATION;
}
