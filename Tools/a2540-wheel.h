// One contact chooses a route. The wheel never replays cursor deltas, taps
// or queued scroll steps. Positive lines are up, negative lines are down.
#ifndef A2540_WHEEL_H
#define A2540_WHEEL_H

#include "a2540-tap.h"

// Sensor coordinates span a diameter of 1. Leave the centre (.20) to
// dwell/drag, and use a smaller release radius for a slightly uneven orbit.
static const double wheelStartRadius = .225;
static const double wheelKeepRadius = .175;

typedef enum {
    WheelIdle, WheelPointer, WheelPending, WheelActive, WheelCancelled
} WheelRoute;

typedef struct {
    bool enabled, rimStart;
    WheelRoute route;
    Position startCursor, anchor;
    double angle, absoluteAngle, pivot, startRadius, minRadius, maxRadius;
    int direction;
    unsigned up, down;
} WheelGate;

static inline void wheelLift(WheelGate *w) {
    *w = (WheelGate){.enabled = w->enabled};
}

static inline int cancelWheel(WheelGate *w) {
    w->route = WheelCancelled;
    return 0;
}

// A straight swipe across the top of the pad can also change polar angle
// by 54 degrees. Require an outward bend away from the start-to-end chord.
static inline bool followsRim(const Simulation *s, double angle) {
    Sample first = s->raw[0], end = s->raw[s->count-1];
    double dx = end.x-first.x, dy = end.y-first.y;
    double length = hypot(dx,dy);
    if (length < .1) return false;
    for (unsigned i=1; i+1<s->count; i++) {
        double x = s->raw[i].x-first.x, y = s->raw[i].y-first.y;
        double u = (x*dx + y*dy)/(length*length);
        double bend = (x*dy - y*dx)/length;
        if (u > .25 && u < .75 && (angle > 0 ? bend : -bend) >= .018) return true;
    }
    return false;
}

// Call once per fresh sample after pointerStep's input and foreground guards.
// The gate also checks displacement from the *original* system cursor so
// small movements from other pointing devices take precedence.
static inline int wheelStep(WheelGate *w, const Simulation *s, const PointerTest *p,
                            Position current, bool busy) {
    if (!w->enabled) return 0;
    if (w->route == WheelCancelled) return 0;
    if (!p->enabled || p->yieldUntilLift || !s->down || s->blocked || s->stroke.cancelled ||
        !s->count || s->count > maxSamples || p->samples != s->count)
        return cancelWheel(w);
    unsigned i = s->count - 1;
    Sample a = s->raw[i];
    double x = a.x - .5, y = a.y - .5, r = hypot(x,y);
    if (!i) {
        w->rimStart = r >= wheelStartRadius;
        w->route = w->rimStart ? WheelPending : WheelPointer;
        w->anchor = (Position){x,y};
        w->startCursor = current;
        w->startRadius = w->minRadius = w->maxRadius = r;
    }
    if (w->route == WheelPointer) return 0;
    if (w->route == WheelIdle || busy || !sameCursor(current,w->startCursor))
        return cancelWheel(w);
    if (!i) return 0;
    double dt = a.time - s->raw[i-1].time;
    if (dt <= 0 || dt > .09) return cancelWheel(w);
    w->minRadius = fmin(w->minRadius,r);
    w->maxRadius = fmax(w->maxRadius,r);
    // Do not absorb a straight radial swipe in the wider ring. Hand off
    // only before rotation, without replaying buffered motion or a tap.
    if (w->route == WheelPending && w->absoluteAngle < 18) {
        double radial = fabs(r-w->startRadius);
        double chord = hypot(a.x-s->raw[0].x,a.y-s->raw[0].y);
        if (r < wheelKeepRadius || (radial >= .06 && radial >= .85*chord)) {
            w->route = WheelPointer;
            return 0;
        }
    }
    if (r < wheelKeepRadius) return cancelWheel(w);
    Position b = w->anchor;
    if (fabs(r-hypot(b.x,b.y)) > .12) return cancelWheel(w);
    if (hypot(x-b.x,y-b.y) < .012)
        return 0;
    // Signed angle between radius vectors, including across +/-180 degrees.
    double step = atan2(b.x*y - b.y*x, b.x*x + b.y*y) * 180 / acos(-1.);
    if (!isfinite(step) || fabs(step) > 26) return cancelWheel(w);
    w->anchor = (Position){x,y};
    w->angle += step;
    w->absoluteAngle += fabs(step);
    int line;
    if (w->route == WheelPending) {
        if (fabs(w->angle) < 54 || s->count < 5 || a.time - s->stroke.startTime < .07)
            return 0;
        if (fabs(w->angle) < .80*w->absoluteAngle ||
            w->maxRadius - w->minRadius > .145 || s->stroke.motionStart > .80)
            return cancelWheel(w);
        if (!followsRim(s,w->angle)) return 0;
        w->route = WheelActive;
        line = w->angle > 0 ? 1 : -1;
        w->pivot = w->angle;
    } else {
        double progress = w->angle - w->pivot;
        // Reversing direction takes a larger turn, to reject hand tremor.
        bool reverse = progress * w->direction < 0;
        if (fabs(progress) < (reverse ? 30 : 18)) return 0;
        line = progress > 0 ? 1 : -1;
        if (reverse) w->pivot = w->angle;
        else w->pivot += line * 18;
    }
    w->direction = line;
    if (line > 0) w->up++;
    else w->down++;
    return line;
}

// A rim start reserves motion during recognition, even if no line is ever
// emitted. Once reserved it can never cause a left click on release.
static inline bool routeToWheel(WheelGate *w, TapGate *tap, const Simulation *s,
                                const PointerTest *p, Position current, bool busy, int *line) {
    *line = wheelStep(w,s,p,current,busy);
    if (!w->enabled) return false;
    if (w->rimStart && tap->enabled) rejectTap(tap,"outer-ring");
    return w->route != WheelPointer;
}

#endif
