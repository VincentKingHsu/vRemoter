// Two optional A2540 holds. No keyboard monitoring, repeat or short action.
#ifndef A2540_BUTTON_HOLD_H
#define A2540_BUTTON_HOLD_H
#include <stdbool.h>
#include <math.h>

typedef enum { HoldNone, HoldCopy, HoldPaste, CenterButton } HoldAction;
typedef struct {
    unsigned pressed;
    HoldAction pending;
    double began;
} ButtonHold;

// The action fires on a clean release only. An overlap, lost context,
// missing key-down or stale report can never become a shortcut.
static inline HoldAction holdChange(ButtonHold *h, HoldAction action, int value,
                                    double now, bool valid) {
    if (action!=HoldCopy && action!=HoldPaste) return HoldNone;
    unsigned bit=1u<<action;
    if (!valid || !isfinite(now) || (value!=0 && value!=1)) h->pending=HoldNone;
    if (value==1) {
        if (h->pressed & bit) return HoldNone;
        h->pending=(!h->pressed && valid && isfinite(now)) ? action : HoldNone;
        h->pressed|=bit;
        h->began=now;
        return HoldNone;
    }
    if (value!=0 || !(h->pressed & bit)) return HoldNone;
    h->pressed&=~bit;
    double duration=now-h->began;
    bool fire=valid && h->pending==action && !h->pressed &&
              duration>=.65 && duration<=4.;
    h->pending=HoldNone;
    return fire ? action : HoldNone;
}
#endif
