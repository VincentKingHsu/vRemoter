// Each complete press generates one pair. The second pair carries clickState
// 2, never two extra pairs. No delayed single click or persistent mouse down.
#ifndef A2540_CENTER_H
#define A2540_CENTER_H
#include "a2540-simulation.h"

typedef struct {
    bool down, eligible, previous;
    Position point, lastPoint;
    int64_t target, lastTarget;
    double began, lastDown, lastUp;
} CenterPress;

static inline void cancelCenter(CenterPress *c) {
    c->eligible=c->previous=false;
}

// A gap separates the two actions. A late release must never fall
// back to an ordinary left click. The probe and scoped trials stay short-only.
enum { CenterRight=3 };
static inline int centerLongAction(double seconds) {
    if (seconds>=.65 && seconds<=1.45) return CenterRight;
    return 0;
}

static inline int centerChangeMode(CenterPress *c, int value, double time, Position point,
                                   int64_t target, double interval, bool valid, bool extended) {
    valid=valid && isfinite(time) && isfinite(point.x) && isfinite(point.y) && target>0;
    if (!valid || (value!=0 && value!=1)) cancelCenter(c);
    if (value==1 && !c->down) {
        c->down=true;
        c->began=time;
        c->target=target;
        c->point=point;
        c->eligible=valid && (!c->lastUp || time-c->lastUp>=.035);
    }
    if (value!=0 || !c->down) return 0;
    c->down=false;
    double duration=time-c->began;
    c->lastUp=isfinite(time) ? time : 0;
    if (!valid || !c->eligible || target!=c->target || !(duration>=.02) ||
        hypot(point.x-c->point.x,point.y-c->point.y)>1) {
        cancelCenter(c);
        return 0;
    }
    if (duration>.50) {
        cancelCenter(c);
        return extended ? centerLongAction(duration) : 0;
    }
    bool second=c->previous && c->lastTarget==target && c->began>c->lastDown &&
        c->began-c->lastDown<=interval &&
        hypot(point.x-c->lastPoint.x,point.y-c->lastPoint.y)<=4.;
    c->eligible=false;
    c->previous=!second;
    c->lastDown=c->began;
    c->lastPoint=point;
    c->lastTarget=target;
    return second ? 2 : 1;
}

static inline int centerChange(CenterPress *c, int value, double time, Position point,
                               int64_t target, double interval, bool valid) {
    return centerChangeMode(c,value,time,point,target,interval,valid,false);
}
#endif
