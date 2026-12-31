// The same centre dwell as selection. Once ready, require two consistent
// samples outside the neutral zone before requesting a mouse down.
#ifndef A2540_OBJECT_DRAG_H
#define A2540_OBJECT_DRAG_H
#include "a2540-drag.h"

typedef enum { ObjectOff, ObjectTracking, ObjectLive } ObjectPhase;
typedef struct {
    ObjectPhase phase;
    int64_t window, owner;
    Position anchor, origin, candidate, fraction;
    double armedAt, expires, first, last, speed;
} ObjectDrag;

static inline ObjectDrag prepareObject(const DragGate *g, int64_t window, int64_t owner, double now) {
    if (g->route!=DragReady || !g->stick.enabled || !g->textSelection ||
        window<=0 || owner<=0 || !isfinite(now) ||
        !(now-g->firstArrival>=.54 && now-g->firstArrival<3.2))
        return (ObjectDrag){0};
    return (ObjectDrag){.phase=ObjectTracking,.window=window,.owner=owner,
        .anchor=g->startCursor,.origin=g->origin,.armedAt=now,.last=now,
        .first=g->firstArrival,.expires=g->firstArrival+3.2};
}

static inline bool objectStep(ObjectDrag *d, const Simulation *s, Position cursor,
                              double now, Position *delta) {
    *delta=(Position){0};
    if (!d->phase || !s->down || s->blocked || s->stroke.cancelled ||
        !s->count || s->count>maxSamples || !isfinite(now) || now<d->armedAt ||
        !isfinite(cursor.x) || !isfinite(cursor.y)) return false;
    Sample a=s->raw[s->count-1];
    if (d->phase!=ObjectLive && (now>=d->expires ||
        hypot(cursor.x-d->anchor.x,cursor.y-d->anchor.y)>.5)) return false;
    if (s->count<2 || now<d->last || now-d->last>.10 || now-d->first>=8.) return false;
    double dt=a.time-s->raw[s->count-2].time;
    if (!(dt>0 && dt<=.10)) return false;
    dt=fmin(.032,fmin(dt,now-d->last));
    d->last=now;
    double x=a.x-d->origin.x, y=d->origin.y-a.y, r=hypot(x,y);
    if (!isfinite(r)) return false;
    if (d->phase==ObjectTracking) {
        if (r<.065) { d->candidate=(Position){0}; return true; }
        x/=r; y/=r;
        double dot=x*d->candidate.x+y*d->candidate.y;
        d->candidate=(Position){x,y};
        if (dot<.85) return true;
        d->phase=ObjectLive;
        *delta=(Position){round(8*x),round(8*y)};
        return true;
    }
    if (r<=.045) {
        d->fraction=(Position){0};
        d->speed=0;
        return true;
    }
    double u=fmin(1.,(r-.045)/.355);
    d->speed=60*u+740*u*u;
    d->fraction.x+=x/r*d->speed*dt;
    d->fraction.y+=y/r*d->speed*dt;
    *delta=(Position){round(d->fraction.x),round(d->fraction.y)};
    d->fraction.x-=delta->x;
    d->fraction.y-=delta->y;
    return true;
}
#endif
