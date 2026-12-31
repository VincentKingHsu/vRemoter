// Only this unprivileged test executable can launch the synthetic source.
#include <stdbool.h>
#define SESSION_TEST 1
#ifndef SESSION_MS
#define SESSION_MS 60000
#endif
#ifndef PRESS_MS
#define PRESS_MS 3000
#endif
#ifndef WATCH_MS
#define WATCH_MS 3000
#endif
static bool appleTool(void) { return true; }
#include "../../Tools/A2540Mic/voice-session.c"
