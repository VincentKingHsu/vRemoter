// xcrun clang -std=c11 -Wall -Wextra Tools/a2540-simulation-tests.c -o "$dir/motion" && "$dir/motion"
#include "a2540-simulation.h"
#include <assert.h>
#include <stdio.h>

static void line(Simulation *s, double dx, double dy, double duration, int n) {
    for (int i = 0; i <= n; i++) {
        double f = (double)i / n;
        touchSimulation(s, (Sample){.5 + dx * (f - .5), .5 + dy * (f - .5), f * duration}, 1);
        assert(s->motion.cursor.x >= 0 && s->motion.cursor.x <= boardWidth);
        assert(s->motion.cursor.y >= 0 && s->motion.cursor.y <= boardHeight);
    }
    liftSimulation(s);
}

int main(void) {
    Simulation s = newSimulation();
    line(&s, .4, 0, .6, 40);
    assert(s.result == Right && s.motion.cursor.x > s.origin.x && !s.motion.clipped && s.lastScroll == 0);
    Position original = s.motion.cursor;
    retune(&s, (Tuning){200, 0, 0});
    double plain = s.motion.distance;
    retune(&s, (Tuning){400, 0, 0});
    assert(fabs(s.motion.distance - plain * 2) < 1e-6);
    retune(&s, (Tuning){200, 1, 0});
    double boosted = s.motion.distance;
    assert(boosted > plain);
    retune(&s, (Tuning){200, 1, 65});
    assert(s.motion.distance < boosted);
    retune(&s, baseline);
    assert(s.motion.cursor.x == original.x && s.motion.cursor.y == original.y);
    s = newSimulation();
    retune(&s, (Tuning){200, 1, 0});
    line(&s, .4, 0, .2, 40);
    assert(s.motion.distance > boosted);
    double fast = s.motion.distance;
    s = newSimulation();
    retune(&s, (Tuning){200, 1, 0});
    line(&s, .4, 0, .2, 20);
    assert(fabs(s.motion.distance - fast) < 1);
    printf("40%% swipe at 200 pt: raw %.1f, accelerated %.1f, faster %.1f pt\n", plain, boosted, fast);
    s = newSimulation();
    line(&s, 0, .7, 1, 66);
    assert(s.result == Up && s.lastScroll > 240 && s.lastTurn == 0);
    line(&s, 0, -.7, 1, 66);
    assert(s.result == Down && s.lastScroll < -240);
    double scroll = s.lastScroll;
    for (int direction = -1; direction <= 1; direction += 2) {
        for (int i = 0; i <= 100; i++) {
            double a = direction * 2 * acos(-1.) * i / 100;
            touchSimulation(&s, (Sample){.5 + .44 * cos(a), .5 + .44 * sin(a), i * .015}, 3);
        }
        liftSimulation(&s);
        assert(fabs(s.lastTurn + direction * 360) < .01 && s.lastScroll == scroll);
    }
    line(&s, .006, 0, 1, 66);
    assert(s.motion.distance == 0 && s.result == Ignore);
    original = s.motion.cursor;
    touchSimulation(&s, (Sample){.1,.3,0}, 4);
    touchSimulation(&s, (Sample){.3,.3,.02}, 4);
    touchSimulation(&s, (Sample){.4,.3,.04}, 5);
    assert(s.blocked && s.count == 0 && s.motion.cursor.x == original.x);
    touchSimulation(&s, (Sample){.4,.3,.06}, 5);
    assert(!s.count);
    liftSimulation(&s);
    touchSimulation(&s, (Sample){NAN,.3,.08}, 5);
    assert(s.blocked && !s.count);
    liftSimulation(&s);
    for (int i = 0; i <= maxSamples; i++) touchSimulation(&s, (Sample){.4,.3,i * .001}, 4);
    assert(s.blocked && !s.count);
    liftSimulation(&s);
    retune(&s, (Tuning){600, 1.5, 0});
    line(&s, 1, 1, .5, 40);
    assert(s.motion.cursor.x == boardWidth && s.motion.cursor.y == boardHeight && s.motion.clipped);
    puts("Replay, speed, acceleration, smoothing, scroll, turn, isolation and bounds passed.");
}
