#pragma once
// The standalone trials keep their original four-second safety limit.
// Only the embedded developer session can use the larger per-press budget.
#ifdef VR_DEV_VOICE
enum { micHoldSeconds = 60 };
#else
enum { micHoldSeconds = 4 };
#endif
