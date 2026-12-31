// Motion math only, with no system I/O. Only the preview clips to the
// drawing board or replays a stroke when a control changes.
#ifndef A2540_SIMULATION_H
#define A2540_SIMULATION_H

#include "a2540-gestures.h"
#include <stdint.h>

enum { boardWidth = 616, boardHeight = 356, maxSamples = 640 };
typedef struct { double x, y; } Position;
typedef struct { double x, y, time; } Sample;
typedef struct { double speed, acceleration, smoothingMS; } Tuning;
static const Tuning baseline = {160, .45, 12};

typedef struct {
    Position cursor, target, anchor;
    double distance, gain;
    bool clipped;
} Motion;

typedef struct {
    Tuning tuning;
    Motion motion;
    Position origin, path[maxSamples];
    Sample raw[maxSamples];
    unsigned count;
    Stroke stroke;
    int32_t contact;
    bool down, blocked;
    double lastScroll, lastTurn;
    Gesture result;
} Simulation;

static inline Simulation newSimulation(void) {
    Position center = {boardWidth / 2., boardHeight / 2.};
    return (Simulation){.tuning = baseline, .origin = center,
                        .motion = {.cursor = center, .target = center}};
}

static inline double constrain(double v, double limit) {
    return fmax(0, fmin(limit, v));
}

// A small radial dead zone absorbs sensor jitter. Acceleration depends on
// input velocity (diameters/s), and smoothing uses elapsed time, not frames.
static inline void advanceMotion(Motion *m, Tuning tuning, Position origin,
                                 const Sample *samples, unsigned i, bool preview) {
    Sample a = samples[i];
    if (!i) {
        *m = (Motion){.cursor = origin, .target = origin,
                      .anchor = {a.x, a.y}, .gain = 1};
    } else {
        double dt = fmax(.001, a.time - samples[i - 1].time);
        double x = a.x - m->anchor.x, y = a.y - m->anchor.y;
        double length = hypot(x, y);
        // Follow the finger at the edge of the dead zone. A slow movement
        // smaller than the zone on any one frame is still preserved.
        if (length > .009) {
            double fraction = (length - .009) / length;
            x *= fraction;
            y *= fraction;
            m->anchor.x += x;
            m->anchor.y += y;
            double velocity = (length - .009) / dt;
            m->gain = 1 + tuning.acceleration * velocity / (velocity + 1);
            double scale = tuning.speed * m->gain;
            double tx = m->target.x + scale * x, ty = m->target.y + scale * y;
            m->target.x = preview ? constrain(tx, boardWidth) : tx;
            m->target.y = preview ? constrain(ty, boardHeight) : ty;
            if (m->target.x != tx || m->target.y != ty) m->clipped = true;
        }
        double tau = tuning.smoothingMS / 1000;
        double alpha = tau > 0 ? -expm1(-dt / tau) : 1;
        double dx = (m->target.x - m->cursor.x) * alpha;
        double dy = (m->target.y - m->cursor.y) * alpha;
        m->distance += hypot(dx, dy);
        m->cursor.x += dx;
        m->cursor.y += dy;
    }
}

static inline void simulatePoint(Simulation *sim, unsigned i) {
    advanceMotion(&sim->motion, sim->tuning, sim->origin, sim->raw, i, true);
    sim->path[i] = sim->motion.cursor;
}

static inline void retune(Simulation *sim, Tuning tuning) {
    sim->tuning = tuning;
    for (unsigned i = 0; i < sim->count; i++) simulatePoint(sim, i);
}

// Cancel unsafe contacts until a release. A partial path must never carry
// momentum, cursor offset or measurements into the next stroke.
static inline void cancelSimulation(Simulation *sim, const char *reason) {
    if (!sim->down) sim->origin = sim->motion.cursor;
    sim->motion = (Motion){.cursor = sim->origin, .target = sim->origin};
    sim->stroke = (Stroke){.cancelled = reason};
    sim->result = Ignore;
    sim->count = 0;
    sim->down = false;
    sim->blocked = true;
}

static inline void touchSimulationWithLimit(Simulation *sim, Sample a, int32_t contact,
                                            double contactLimit) {
    if (sim->blocked) return;
    if (!sim->down) {
        sim->down = true;
        sim->contact = contact;
        sim->origin = sim->motion.cursor;
        sim->stroke = (Stroke){0};
        sim->count = 0;
        sim->result = Ignore;
    }
    if (sim->contact != contact || sim->count >= maxSamples) {
        cancelSimulation(sim, "contact");
        return;
    }
    addPoint(&sim->stroke, a.x, a.y, a.time);
    if (sim->stroke.cancelled || a.time - sim->stroke.startTime > contactLimit) {
        cancelSimulation(sim, sim->stroke.cancelled ? sim->stroke.cancelled : "too-long");
        return;
    }
    sim->raw[sim->count] = a;
    simulatePoint(sim, sim->count);
    sim->count++;
}

static inline void touchSimulation(Simulation *sim, Sample a, int32_t contact) {
    touchSimulationWithLimit(sim,a,contact,5.);
}

// Cursor preview is free-form, including diagonals. Only a confirmed
// medium-sensitivity swipe or ring gesture updates a measurement on lift.
static inline void liftSimulation(Simulation *sim) {
    sim->blocked = false;
    if (!sim->down) return;
    sim->down = false;
    sim->result = decide(&sim->stroke, profiles[1]).gesture;
    if (sim->result == Up || sim->result == Down)
        sim->lastScroll = (sim->stroke.y - sim->stroke.y0) * boardHeight;
    if (sim->result == Clockwise || sim->result == Counterclockwise)
        sim->lastTurn = -sim->stroke.angle; // Clockwise positive in the UI.
}

#endif
