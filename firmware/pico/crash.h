#ifndef FP486_CRASH_H
#define FP486_CRASH_H

// A Pico that faults, panics or stops polling restarts, and keeps what it
// was doing for the console's `crash` command.
void crash_watch_start(void);
void crash_alive(void);
void crash_print(void);
void crash_test(const char *kind);

#endif
