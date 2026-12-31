// Single-contact diagnostics in normalized pad coordinates (+Y is up).
// Keep this independent of macOS APIs. No actions are sent to the system.
#ifndef A2540_GESTURES_H
#define A2540_GESTURES_H

#include <math.h>
#include <stdbool.h>
#include <stddef.h>

typedef struct {
    double swipe, arcDegrees;
} Sensitivity;

// Compare thresholds against the same stroke, from sensitive to conservative.
static const Sensitivity profiles[] = {{.10, 60}, {.18, 90}, {.26, 120}};
enum { profileCount = sizeof profiles / sizeof profiles[0] };

typedef struct {
    unsigned samples;
    double startTime, time, x0, y0, x, y;
    double travel, reach, closest, motionStart;
    double rimTravel, angle, absoluteAngle;
    const char *cancelled;
} Stroke;

// Pass monotonically timed, normalized points from one contact. Ignore
// sub-threshold jitter relative to the last accepted point so slow motion
// still accumulates. A break invalidates the entire contact until lift.
static inline void addPoint(Stroke *s, double x, double y, double t) {
    if (s->cancelled) return;
    if (!isfinite(x) || !isfinite(y) || !isfinite(t) || x < 0 || x > 1 || y < 0 || y > 1) {
        s->cancelled = "invalid";
        return;
    }
    double radius = hypot(x - .5, y - .5);
    if (s->samples++ == 0) {
        s->x = s->x0 = x;
        s->y = s->y0 = y;
        s->startTime = s->time = t;
        s->closest = radius;
        s->motionStart = -1;
        return;
    }
    if (t < s->time || t - s->time > .25) {
        s->cancelled = "time-gap";
        return;
    }
    s->time = t;
    double step = hypot(x - s->x, y - s->y);
    if (step > .35) {
        s->cancelled = "jump";
        return;
    }
    if (step < .012) return;
    s->travel += step;
    s->reach = fmax(s->reach, hypot(x - s->x0, y - s->y0));
    s->closest = fmin(s->closest, radius);
    if (s->reach >= .05 && s->motionStart < 0) s->motionStart = t - s->startTime;

    // Measure only consecutive points on the outer ring. Cross/dot avoids
    // a spurious full turn at the -pi/+pi boundary or across the center.
    double ax = s->x - .5, ay = s->y - .5, bx = x - .5, by = y - .5;
    if (radius >= .29 && hypot(ax, ay) >= .29) {
        double delta = atan2(ax * by - ay * bx, ax * bx + ay * by) * 180 / acos(-1.0);
        s->angle += delta;
        s->absoluteAngle += fabs(delta);
        s->rimTravel += step;
    }
    s->x = x;
    s->y = y;
}

typedef enum { Ignore, Left, Right, Up, Down, Clockwise, Counterclockwise } Gesture;
static const char *const gestureNames[] = {"ignore", "left", "right", "up", "down", "cw", "ccw"};
typedef struct {
    Gesture gesture;
    const char *reason;
} Decision;

static inline Decision ignoreStroke(const char *reason) {
    return (Decision){Ignore, reason};
}

// Decide once, at lift. A partial arc on the rim never becomes a swipe
// merely because the angular threshold was raised.
static inline Decision decide(const Stroke *s, Sensitivity p) {
    if (s->cancelled) return ignoreStroke(s->cancelled);
    double duration = s->time - s->startTime;
    if (s->samples < 4 || duration < .04 || (duration < .12 && s->reach < .18))
        return ignoreStroke("brief");
    if (s->reach < .05) return ignoreStroke(duration >= .5 ? "hold" : "still");
    if (duration > 5) return ignoreStroke("too-long");
    bool rested = s->motionStart > .80;
    if (s->rimTravel >= .75 * s->travel) {
        if (fabs(s->angle) < p.arcDegrees) return ignoreStroke("short-arc");
        if (fabs(s->angle) < .80 * s->absoluteAngle) return ignoreStroke("arc-reversal");
        if (rested && fabs(s->angle) < 180) return ignoreStroke("rest-then-move");
        return (Decision){s->angle < 0 ? Clockwise : Counterclockwise, NULL};
    }
    double dx = s->x - s->x0, dy = s->y - s->y0;
    double major = fmax(fabs(dx), fabs(dy)), minor = fmin(fabs(dx), fabs(dy));
    if (s->closest > .30) return ignoreStroke("edge");
    if (hypot(dx, dy) < .76 * s->travel) return ignoreStroke("indirect");
    if (major < 1.7 * minor) return ignoreStroke("diagonal");
    // Resting a finger before a deliberate long sweep is common. Keep
    // short slips suppressed even on the most sensitive setting.
    if (rested && major < .50) return ignoreStroke("rest-then-move");
    if (major < p.swipe) return ignoreStroke("short");
    if (fabs(dx) > fabs(dy)) return (Decision){dx < 0 ? Left : Right, NULL};
    return (Decision){dy < 0 ? Down : Up, NULL};
}

#endif
