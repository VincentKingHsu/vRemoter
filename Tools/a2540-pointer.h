// Safety gate and relative motion for the standalone A2540 test window.
// No OS calls here. Only the live callback may deliver a step to the cursor.
#ifndef A2540_POINTER_H
#define A2540_POINTER_H

#include "a2540-simulation.h"

enum { pointerSeconds = 90, backgroundIdleSeconds = 300 };
typedef struct {
    bool enabled, yieldUntilLift;
    double started, idleDeadline;
    Motion motion;
    Position sent, previous;
    unsigned samples;
} PointerTest;

static inline void pointerOff(PointerTest *p) {
    *p = (PointerTest){0};
}

static inline void pointerOn(PointerTest *p, double now, const Simulation *s) {
    *p = (PointerTest){.enabled = true, .started = now,
                       .yieldUntilLift = s->down || s->blocked};
}

static inline double pointerDeadline(const PointerTest *p) {
    return p->idleDeadline ? p->idleDeadline : p->started+pointerSeconds;
}

static inline bool pointerAllowed(const PointerTest *p, double now, bool foreground) {
    return p->enabled && foreground && now >= p->started && now < pointerDeadline(p);
}

// Only the explicit desktop mode sets idleDeadline. Neither a timer tick
// nor an event queued when the previous deadline expired can rearm it.
static inline void pointerActivity(PointerTest *p, double now) {
    if (p->idleDeadline && pointerAllowed(p,now,true))
        p->idleDeadline=fmax(p->idleDeadline,now+backgroundIdleSeconds);
}

static inline void pointerLift(PointerTest *p) {
    p->yieldUntilLift = false;
    p->samples = 0;
    p->sent = (Position){0};
    p->motion = (Motion){0};
}

// The caller supplies a *current* position in Quartz coordinates (+Y down).
// Return only the next small, whole-point delta. Keep subpoint motion in
// the running total and never warp back to an old desktop position.
static inline Position pointerStep(PointerTest *p, const Simulation *s, Position current,
                                   double arrival, double now, bool foreground, bool pressed) {
    Position none = {0};
    if (!pointerAllowed(p, now, foreground)) {
        pointerOff(p);
        return none;
    }
    if (p->yieldUntilLift) return none;
    if (pressed || !s->down || s->blocked || s->stroke.cancelled ||
        !isfinite(current.x) || !isfinite(current.y) || !isfinite(arrival) ||
        arrival < p->started || arrival > now || now - arrival > .10 ||
        s->count != p->samples + 1 || s->count > maxSamples ||
        (p->samples && hypot(current.x - p->previous.x, current.y - p->previous.y) > 1.0)) {
        p->yieldUntilLift = true;
        return none;
    }
    p->previous = current;
    // This independent integrator never replays UI changes or hits the
    // simulated canvas limits. Every new finger starts with zero movement.
    advanceMotion(&p->motion, baseline, none, s->raw, p->samples, false);
    p->samples++;
    Position cumulative = {round(p->motion.cursor.x), -round(p->motion.cursor.y)};
    Position delta = {cumulative.x - p->sent.x, cumulative.y - p->sent.y};
    if (!isfinite(delta.x) || !isfinite(delta.y) || hypot(delta.x, delta.y) > 40) {
        p->yieldUntilLift = true;
        return none;
    }
    p->sent = cumulative;
    return delta;
}

#endif
