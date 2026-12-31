// Hardware-free regression tests. From the repository root:
//   dir=$(mktemp -d)
//   xcrun clang -std=c11 -Wall -Wextra Tools/a2540-gesture-tests.c -o "$dir/tests" && "$dir/tests"
#include "a2540-gestures.h"
#include <stdio.h>
#include <stdlib.h>

static unsigned cases;

static void expect(const char *name, Stroke s, Gesture high, Gesture medium, Gesture low) {
    Gesture expected[] = {high, medium, low};
    for (int i = 0; i < profileCount; i++) {
        Decision d = decide(&s, profiles[i]);
        if (d.gesture != expected[i]) {
            fprintf(stderr, "%s [%d] expected %s, got %s\n", name, i,
                    gestureNames[expected[i]], d.reason ? d.reason : gestureNames[d.gesture]);
            exit(1);
        }
    }
    cases++;
}

static void line(Stroke *s, double x, double y, double dx, double dy, int steps) {
    for (int i = 0; i <= steps; i++)
        addPoint(s, x + dx * i / steps, y + dy * i / steps, s->time + .016);
}

static Stroke swipe(double dx, double dy) {
    Stroke s = {0};
    line(&s, .5 - dx / 2, .5 - dy / 2, dx, dy, 32);
    return s;
}

static void arc(Stroke *s, double from, double degrees) {
    for (int i = 0; i <= 80; i++) {
        double a = (from + degrees * i / 80) * acos(-1.0) / 180;
        addPoint(s, .5 + .42 * cos(a), .5 + .42 * sin(a), s->time + .016);
    }
}

static void reject(const char *name, Stroke s) {
    expect(name, s, Ignore, Ignore, Ignore);
}

int main(void) {
    expect("right", swipe(.7, .07), Right, Right, Right);
    expect("left", swipe(-.6, -.04), Left, Left, Left);
    expect("up", swipe(.02, .8), Up, Up, Up);
    expect("down", swipe(0, -.7), Down, Down, Down);
    expect("short", swipe(.14, 0), Right, Ignore, Ignore);
    expect("medium", swipe(-.22, 0), Left, Left, Ignore);
    reject("tiny", swipe(.08, 0));
    reject("diagonal", swipe(.6, .55));
    Stroke s = {0};
    arc(&s, -165, -355);
    expect("cw wrap", s, Clockwise, Clockwise, Clockwise);
    s = (Stroke){0};
    arc(&s, 160, 360);
    expect("ccw wrap", s, Counterclockwise, Counterclockwise, Counterclockwise);
    s = (Stroke){0};
    arc(&s, 160, 73);
    expect("partial ccw", s, Counterclockwise, Ignore, Ignore);
    s = (Stroke){0};
    arc(&s, -150, -105);
    expect("partial cw", s, Clockwise, Clockwise, Ignore);
    arc(&s, -255, 180);
    reject("turn back", s);
    s = (Stroke){0};
    arc(&s, 170, 35);
    reject("rim brush", s);
    s = swipe(.65, 0);
    line(&s, .825, .5, -.5, 0, 30);
    reject("backtrack", s);
    s = (Stroke){0};
    line(&s, .5, .5, .005, 0, 2);
    reject("tap", s);
    for (int i = 0; i < 70; i++)
        addPoint(&s, .5 + .01 * sin(i), .5 + .015 * cos(i), s.time + .016);
    reject("rest jitter", s);
    line(&s, .5, .5, .37, 0, 24);
    reject("slip after resting", s);
    // Reproduce the geometry and timing of the short contact and
    // delayed sweep observed on A2540. These are constructed paths.
    s = (Stroke){0};
    line(&s, .78, .23, -.145, .072, 7);
    reject("brief brush", s);
    s = (Stroke){0};
    line(&s, .06, .41, 0, 0, 60);
    line(&s, .06, .41, .84, .084, 52);
    expect("pause then full sweep", s, Right, Right, Right);
    s = (Stroke){0};
    line(&s, .16, .5, .68, 0, 6);
    expect("fast deliberate sweep", s, Right, Right, Right);
    s = (Stroke){0};
    line(&s, .92, .5, 0, 0, 60);
    arc(&s, 0, 130);
    reject("slip around rim after resting", s);
    s = (Stroke){0};
    line(&s, .92, .5, 0, 0, 60);
    arc(&s, 0, -355);
    expect("pause then full rotation", s, Clockwise, Clockwise, Clockwise);
    s = swipe(.5, 0);
    addPoint(&s, .76, .5, s.time + .35);
    reject("gap", s);
    s = swipe(.5, 0);
    addPoint(&s, .1, .5, s.time + .016);
    reject("jump", s);
    s = swipe(.5, 0);
    addPoint(&s, NAN, .5, s.time + .016);
    reject("invalid", s);
    s = swipe(.5, 0);
    s.cancelled = "interrupted";
    reject("shutdown mid-swipe", s);
    printf("%u synthetic cases passed at %d sensitivities.\n", cases, profileCount);
    return 0;
}
