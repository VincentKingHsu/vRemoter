// Single-tap arbitration for one validated A2540 contact. No OS calls.
#ifndef A2540_TAP_H
#define A2540_TAP_H

#include "a2540-pointer.h"

typedef struct {
    bool enabled, candidate;
    double readyAt, motionAt, ageLimit;
    Position desktopStart, pending;
    const char *rejection;
} TapGate;

// Use host time for the gap between contacts, sensor time within a stroke.
// Latch both thresholds at touch-down: waiting with a finger on the pad
// must never turn a blocked contact into a click.
static const double tapMaxAge = .205;
static const double tapAfterMotion = .55;
static const double tapStrictPeriod = 1.0;
static const double tapStrictAge = .15;

static inline void protectAfterMotion(TapGate *tap, double now) {
    if (!tap->enabled) return;
    tap->motionAt = now;
    tap->readyAt = fmax(tap->readyAt,now+tapAfterMotion);
}

static inline void armTaps(TapGate *tap, double now) {
    *tap = (TapGate){.enabled = true, .readyAt = now + .30};
}

static inline void rejectTap(TapGate *tap, const char *reason) {
    tap->candidate = false;
    tap->pending = (Position){0};
    if (!tap->rejection) tap->rejection = reason;
}

static inline bool sameCursor(Position a, Position b) {
    return hypot(a.x - b.x, a.y - b.y) <= .5;
}

// Buffer only the few points of motion inside tap tolerance. If the finger
// moves away, return that motion once and latch out taps until release.
static inline Position filterTapMotion(TapGate *tap, const Simulation *s,
                                       Position cursor, Position delta, double arrival,
                                       bool competingInput) {
    if (!tap->enabled || !s->down || s->blocked || !s->count) return delta;
    unsigned i = s->count - 1;
    Sample p = s->raw[i], start = s->raw[0];
    if (!i) {
        tap->candidate = true;
        tap->rejection = NULL;
        tap->pending = (Position){0};
        tap->desktopStart = cursor;
        bool recent = tap->motionAt > 0 && arrival < tap->motionAt+tapStrictPeriod;
        tap->ageLimit = recent ? tapStrictAge : tapMaxAge;
        // Still buffer sub-threshold jitter during a bounced touch.
        if (recent && arrival < tap->motionAt+tapAfterMotion) tap->rejection = "after-motion";
        else if (!(arrival >= tap->readyAt)) tap->rejection = "cooldown";
    }
    if (!tap->candidate) return delta;
    if (competingInput || !sameCursor(cursor, tap->desktopStart)) {
        rejectTap(tap, "other-input");
    } else if (p.time - start.time > tap->ageLimit) {
        rejectTap(tap, tap->ageLimit < tapMaxAge ? "after-motion-hold" : "hold");
    } else if (i && p.time - s->raw[i-1].time > .075) {
        rejectTap(tap, "gap");
    } else if (hypot(p.x - .5, p.y - .5) > .46 ||
               hypot(p.x - start.x, p.y - start.y) > .04 || s->stroke.travel > .075) {
        Position combined = {delta.x + tap->pending.x, delta.y + tap->pending.y};
        if (hypot(combined.x, combined.y) <= 40) delta = combined;
        rejectTap(tap, "edge-or-travel");
    } else {
        tap->pending.x += delta.x;
        tap->pending.y += delta.y;
        return (Position){0};
    }
    return delta;
}

// Consume before pointerLift/liftSimulation reset the contact. Even a second
// release or a late duplicate cannot produce a second click.
static inline bool finishTap(TapGate *tap, const PointerTest *p, const Simulation *s,
                             double release, double arrival, double now, Position cursor,
                             bool validLift, bool foreground, bool competingInput) {
    if (!tap->enabled) return false;
    double age = release - s->stroke.startTime, gap = release - s->stroke.time;
    if (!pointerAllowed(p, now, foreground) || p->yieldUntilLift || !s->down ||
        s->blocked || s->stroke.cancelled || !validLift || p->samples != s->count ||
        competingInput || !sameCursor(cursor,tap->desktopStart))
        rejectTap(tap, "interrupted");
    if (age > tap->ageLimit)
        rejectTap(tap,tap->ageLimit < tapMaxAge ? "after-motion-hold" : "hold");
    if (!(arrival >= tap->readyAt && now >= arrival && now - arrival <= .1 &&
          gap >= 0 && gap <= .075 && age >= .035 && age <= tap->ageLimit && s->count >= 3))
        rejectTap(tap, "timing");
    bool click = tap->candidate && !tap->rejection;
    tap->candidate = false;
    tap->pending = (Position){0};
    tap->readyAt = fmax(tap->readyAt, now + (click ? .45 : .20));
    if (!click && (s->stroke.reach > .04 || s->stroke.travel > .075 || p->yieldUntilLift ||
                   s->blocked || s->stroke.cancelled))
        protectAfterMotion(tap,now);
    return click;
}

#endif
