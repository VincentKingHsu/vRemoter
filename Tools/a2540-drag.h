// One centre dwell followed by a deliberate slide. No system I/O here.
#ifndef A2540_DRAG_H
#define A2540_DRAG_H

#include "a2540-tap.h"
#include "a2540-selection-stick.h"

typedef enum {
    DragIdle, DragPointer, DragPending, DragReady, DragActive, DragCancelled
} DragRoute;

typedef struct {
    bool enabled, textSelection, horizontal;
    DragRoute route;
    double notBefore, firstArrival;
    Position startCursor, origin, sentAtReady;
    double sentY;
    unsigned shortSlideFrames;
    SelectionStick stick;
} DragGate;

static inline double dragLimit(const DragGate *d) {
    return d->textSelection ? 8. : 5.;
}

static inline void dragLift(DragGate *d, double now) {
    *d = (DragGate){.enabled=d->enabled, .textSelection=d->textSelection,
                    .stick={.enabled=d->stick.enabled},
                    .notBefore=fmax(d->notBefore,now+.20)};
}

// For a horizontal text selection, absorb small vertical drift around
// the starting line. Only apply the excess, never replay the entire drift.
static inline void selectionDelta(DragGate *d, const PointerTest *p, Position *delta) {
    if (!d->horizontal) return;
    double raw = p->sent.y-d->sentAtReady.y;
    double y = copysign(fmax(0,fabs(raw)-12),raw);
    delta->y = y-d->sentY;
    d->sentY = y;
}

// Run after the wheel has had first refusal, before tap filtering. While
// pending, the tap gate still sees all raw samples, but no cursor jitter.
// Only DragReady -> DragActive can ask for a new left down.
static inline DragRoute dragStep(DragGate *d, const Simulation *s, const PointerTest *p,
                                 Position cursor, double arrival, bool busy, Position *delta) {
    if (!d->enabled || d->route == DragPointer) return DragPointer;
    if (d->route == DragCancelled || !p->enabled || p->yieldUntilLift || !s->down ||
        !s->count || s->count > maxSamples || s->blocked || s->stroke.cancelled ||
        p->samples != s->count || !isfinite(arrival))
        return d->route = DragCancelled;
    unsigned i = s->count - 1;
    Sample a = s->raw[i], start = s->raw[0];
    if (d->route == DragIdle) {
        // A rim swipe may be handed off to pointer movement mid-stroke.
        // It must never be eligible for drag, even after reaching centre.
        if (i || arrival < d->notBefore || busy || hypot(a.x-.5,a.y-.5) > .20)
            return d->route = DragPointer;
        d->startCursor = cursor;
        d->firstArrival = arrival;
        d->route = DragPending;
    }
    if (busy || (d->route != DragActive && !sameCursor(d->startCursor,cursor)) ||
        (i && (a.time <= s->raw[i-1].time || a.time - s->raw[i-1].time > .12)))
        return d->route = DragCancelled;
    if (d->route == DragActive) {
        if (d->stick.enabled) {
            if (!d->textSelection || !i || arrival < d->stick.lastArrival ||
                arrival - d->stick.lastArrival > .1 || a.time-s->raw[i-1].time > .1 ||
                arrival-d->firstArrival >= dragLimit(d))
                return d->route = DragCancelled;
            *delta=stickStep(&d->stick,d->origin,a,a.time-s->raw[i-1].time,arrival,false);
            return DragActive;
        }
        selectionDelta(d,p,delta);
        return DragActive;
    }
    double age = a.time - start.time;
    if (d->route == DragPending) {
        if (hypot(a.x-start.x,a.y-start.y) > .04 || s->stroke.travel > .085) {
            // Replay the small buffered movement exactly once on a normal swipe.
            if (hypot(p->sent.x,p->sent.y) <= 40) *delta = p->sent;
            return d->route = DragPointer;
        }
        *delta = (Position){0};
        if (age >= .56 && arrival - d->firstArrival >= .54 && i >= 8) {
            d->origin = (Position){a.x,a.y};
            d->sentAtReady = p->sent;
            d->route = DragReady;
        }
        return d->route;
    }
    double readyLimit = d->textSelection ? 3.2 : 2.2;
    if (age > readyLimit || arrival - d->firstArrival > readyLimit)
        return d->route = DragCancelled;
    *delta = (Position){p->sent.x-d->sentAtReady.x,p->sent.y-d->sentAtReady.y};
    double distance = hypot(delta->x,delta->y);
    if (distance > 40) return d->route = DragCancelled;
    if (d->stick.enabled) {
        if (!d->textSelection) return d->route=DragCancelled;
        // Require consecutive samples beyond the dead zone in the same
        // direction. Until that point no mouse button has been pressed.
        StickDirection next=stickDirection(StickNeutral,a.x-d->origin.x,d->origin.y-a.y);
        bool confirmed=next!=StickNeutral && next==d->stick.direction;
        d->stick.direction=next;
        *delta=(Position){0};
        if (!confirmed || distance < 6) return DragReady;
        *delta=stickStep(&d->stick,d->origin,a,0,arrival,true);
        d->horizontal=stickHorizontal(next);
        return d->route=DragActive;
    }
    double reach = hypot(a.x-d->origin.x,a.y-d->origin.y);
    // Keep the original start for deliberate slides. In the TextEdit
    // fixture only, a shorter selection needs two consecutive samples.
    if (d->textSelection && reach >= .045 && distance >= 6) d->shortSlideFrames++;
    else d->shortSlideFrames = 0;
    if (distance >= 6 && (reach >= .06 || d->shortSlideFrames >= 2)) {
        d->horizontal = d->textSelection && fabs(delta->x) >= 6 &&
                        fabs(delta->x) >= 1.5*fabs(delta->y);
        selectionDelta(d,p,delta);
        return d->route = DragActive;
    }
    *delta = (Position){0};
    return DragReady;
}
#endif
