// Stage 11. This runs only after wheel and drag arbitration grants a swipe.
// There is deliberately no independent motion timer.
#ifndef A2540_HYBRID_H
#define A2540_HYBRID_H
#include "a2540-simulation.h"

typedef enum { HybridRelative, HybridWaiting, HybridCruise, HybridBrake } HybridRoute;
typedef struct {
    HybridRoute route;
    Position anchor, fraction;
    double since, arrival, lastArrival, rate;
} HybridMotion;

static inline Position hybridRound(HybridMotion *h, Position d) {
    double x=d.x+h->fraction.x, y=d.y+h->fraction.y;
    double limit=39./fmax(39.,hypot(x,y));
    x*=limit; y*=limit;
    Position p={round(x),round(y)};
    h->fraction=(Position){x-p.x,y-p.y};
    return p;
}

static inline Position hybridStep(HybridMotion *h, const Simulation *s, double arrival,
                                   Position relative, bool fromRim) {
    Position zero={0};
    if (!s->down || s->blocked || s->stroke.cancelled || !s->count ||
        s->count>maxSamples || !isfinite(arrival)) {
        *h=(HybridMotion){0};
        return zero;
    }
    unsigned i=s->count-1;
    Sample p=s->raw[i], start=s->raw[0];
    double x=p.x-.5, y=.5-p.y, r=hypot(x,y);
    double frame=i ? p.time-s->raw[i-1].time : 0;
    double elapsed=arrival-h->lastArrival;
    if (i && (!(frame>0 && frame<=.09) || (h->lastArrival && (elapsed<0 || elapsed>.09)))) {
        *h=(HybridMotion){.route=HybridBrake};
        return zero;
    }
    h->lastArrival=arrival;
    if (h->route==HybridCruise) {
        if (r<.28) {
            *h=(HybridMotion){.route=HybridBrake};
            return zero;
        }
        // Two-dimensional velocity. Going inward slows and then brakes
        // without moving the pointer backwards to recenter the finger.
        double strength=constrain((r-.28)/.18,1);
        h->rate=120+1080*strength*strength;
        double step=h->rate*fmin(.032,fmin(frame,elapsed))/r;
        return hybridRound(h,(Position){x*step,y*step});
    }
    if (h->route==HybridBrake) {
        // Wait for a stable new centre before returning to relative motion.
        if (r>=.15 || !i || hypot(p.x-s->raw[i-1].x,p.y-s->raw[i-1].y)>=.012)
            h->since=0;
        else if (!h->since) h->since=p.time;
        else if (p.time-h->since>=.06) *h=(HybridMotion){0};
        return zero;
    }
    // A stroke starting on the ring can hand off to ordinary pointer
    // movement, but must never become sustained motion.
    if (!fromRim && hypot(start.x-.5,start.y-.5)<.225 &&
        r>=.325 && hypot(p.x-start.x,p.y-start.y)>=.13) {
        if (h->route!=HybridWaiting || hypot(p.x-h->anchor.x,p.y-h->anchor.y)>.036) {
            h->route=HybridWaiting;
            h->since=p.time;
            h->arrival=arrival;
            h->anchor=(Position){p.x,p.y};
        } else if (p.time-h->since>=.15 && arrival-h->arrival>=.15) {
            h->route=HybridCruise;
            h->fraction=zero;
            return zero;
        }
    } else h->route=HybridRelative;
    if (!i || (!relative.x && !relative.y)) return relative;
    // Keep the existing smoothed precision curve at low speed. Ramp
    // towards 3x the base gain only for deliberate fast travel.
    double v=hypot(p.x-s->raw[i-1].x,p.y-s->raw[i-1].y)/frame;
    double fast=constrain((v-.65)/2.35,1);
    double gain=1+fast*fast*(3-2*fast)*(3./fmax(1.,s->motion.gain)-1);
    return hybridRound(h,(Position){relative.x*gain,relative.y*gain});
}
#endif
