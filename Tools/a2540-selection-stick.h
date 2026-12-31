// Velocity control for the opt-in TextEdit fixture. No timer or system I/O.
#ifndef A2540_SELECTION_STICK_H
#define A2540_SELECTION_STICK_H

#include "a2540-simulation.h"

typedef enum { StickNeutral, StickLeft, StickRight, StickUp, StickDown } StickDirection;
typedef struct {
    bool enabled;
    StickDirection direction;
    double fraction, lastArrival;
} SelectionStick;

static inline bool stickHorizontal(StickDirection direction) {
    return direction == StickLeft || direction == StickRight;
}

// The finger's position at 'ready' is neutral. Lock to a cardinal axis
// until the other axis is clearly dominant to avoid wobbling across lines.
static inline StickDirection stickDirection(StickDirection previous, double x, double y) {
    double ax=fabs(x), ay=fabs(y);
    if (fmax(ax,ay) < (previous == StickNeutral ? .07 : .05)) return StickNeutral;
    bool horizontal = previous == StickNeutral ? ax >= ay :
                      stickHorizontal(previous) ? ay <= 1.4*ax : ax > 1.4*ay;
    if (horizontal) return x < 0 ? StickLeft : StickRight;
    return y < 0 ? StickUp : StickDown;
}

// One fresh touch frame produces at most one small displacement. Do not
// replay the elapsed time of a paused stream or residuals from another axis.
static inline Position stickStep(SelectionStick *stick, Position origin, Sample a,
                                 double frameTime, double arrival, bool begin) {
    double x=a.x-origin.x, y=origin.y-a.y; // Quartz +Y down
    StickDirection next=stickDirection(stick->direction,x,y);
    if (next != stick->direction || next == StickNeutral) stick->fraction=0;
    stick->direction=next;
    double elapsed=arrival-stick->lastArrival;
    stick->lastArrival=arrival;
    if (next == StickNeutral) return (Position){0};
    bool horizontal=stickHorizontal(next);
    double amount=6; // minimum accepted first drag, independent of speed
    if (!begin) {
        double magnitude=fabs(horizontal ? x : y);
        double v=fmin(1.,fmax(0.,(magnitude-.05)/.245));
        double rate=horizontal ? 14+246*v*v : 12+105*v*v;
        double dt=fmax(0.,fmin(.04,fmin(frameTime,elapsed)));
        stick->fraction+=rate*dt;
        amount=floor(stick->fraction);
        stick->fraction-=amount;
    }
    return horizontal ? (Position){copysign(amount,x),0} : (Position){0,copysign(amount,y)};
}
#endif
