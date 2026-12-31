// Pure input arbitration tests. No mouse or device access.
#include "a2540-tap.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

typedef struct {
    Simulation s;
    PointerTest p;
    TapGate tap;
    Position cursor;
    unsigned moved;
} Trial;

static Trial start(void) {
    Trial v = {.s = newSimulation(), .cursor = {300,200}};
    pointerOn(&v.p, 1, &v.s);
    armTaps(&v.tap,1);
    return v;
}

static void point(Trial *v, double t, double x, double y) {
    touchSimulation(&v->s,(Sample){x,y,t},7);
    Position d = pointerStep(&v->p,&v->s,v->cursor,t,t,true,false);
    if (!v->p.yieldUntilLift)
        d = filterTapMotion(&v->tap,&v->s,v->cursor,d,t,false);
    if (d.x || d.y) {
        v->cursor.x += d.x;
        v->cursor.y += d.y;
        v->p.previous = v->cursor;
        v->moved++;
    }
}

static void gentle(Trial *v, double t) {
    for (int j=0;j<7;j++) point(v,t+.015*j,.5+.003*j,.5);
}

static bool lift(Trial *v, double t) {
    bool accepted = finishTap(&v->tap,&v->p,&v->s,t,t,t,v->cursor,true,true,false);
    pointerLift(&v->p);
    liftSimulation(&v->s);
    return accepted;
}

// Approximate the recorded right swipe (15 points, 224 ms, reach .328).
// The following independent contact was stationary for 224 ms. The old
// logs did not record the inter-contact gap, so sweep a range of gaps.
static bool afterSwipe(double gap, double duration) {
    Trial v = start();
    for (int i=0;i<15;i++) point(&v,2+.015*i,.5+.328*i/14,.5);
    assert(v.moved && !lift(&v,2.224));
    unsigned moves = v.moved;
    double t = 2.224+gap;
    for (int i=0;i<15;i++) point(&v,t+duration*i/15,.5,.5);
    assert(v.moved == moves);
    return lift(&v,t+duration);
}

int main(void) {
    for (int ms=0;ms<=2000;ms+=5) {
        double gap = ms*.001;
        assert(!afterSwipe(gap,.224));
        assert(afterSwipe(gap,.120) == (ms>=550));
        assert(afterSwipe(gap,.191) == (ms>=1000));
    }
    assert(!afterSwipe(.51,.056));  // lift after protection ends
    assert(!afterSwipe(.94,.165));  // do not upgrade the limit mid-contact
    assert(afterSwipe(1.2,.056) && afterSwipe(1.2,.204));
    assert(!afterSwipe(1.2,.206));
    puts("Post-swipe gate passed: 401 gaps, stationary 224 ms rejected, quick taps recovered.");
    Trial v = start();
    gentle(&v,2);
    assert(!v.moved && lift(&v,2.105));
    assert(!lift(&v,2.12));
    gentle(&v,2.18);
    assert(!lift(&v,2.285));
    gentle(&v,3);
    assert(lift(&v,3.105) && !v.moved);
    v = start();
    for (int i=0;i<=10;i++) point(&v,2+.015*i,.5+.02*(5-abs(i-5)),.5);
    assert(v.moved && !lift(&v,2.165)); // swipe returns to start
    gentle(&v,2.20);
    assert(!lift(&v,2.305)); // contact bounce after swipe
    v = start();
    for (int i=0;i<10;i++) point(&v,2+i*.015,.5+.025*(i%2),.5);
    assert(!lift(&v,2.15)); // excessive cumulative travel
    v = start();
    for (int i=0;i<7;i++) point(&v,2+i*.015,.98,.5);
    assert(!lift(&v,2.105));
    v = start();
    for (int i=0;i<24;i++) point(&v,2+i*.015,.5,.5);
    assert(!lift(&v,2.36));
    v = start();
    point(&v,2,.5,.5);
    assert(!lift(&v,2.015));
    v = start();
    gentle(&v,1.05);
    assert(!lift(&v,1.155));
    for (int i=0;i<15;i++) {
        v = start();
        gentle(&v,2);
        double t=2.105, now=t;
        bool clean=true, focus=true, pressed=false;
        switch (i) {
            case 0: pointerOff(&v.p); break;
            case 1: v.tap = (TapGate){0}; break;
            case 2: v.cursor.x++; break;
            case 3: pressed=true; break;
            case 4: focus=false; break;
            case 5: clean=false; break;
            case 6: now+=.15; break;
            case 7: cancelSimulation(&v.s,"ambiguous"); break;
            case 8: v.p.yieldUntilLift=true; break;
            case 9: t=now=2.2; break;
            case 10: point(&v,2.12,NAN,.5); break;
            case 11: now=t=91; break;
            case 12: v.p.samples--; break;
            case 13: t=NAN; break;
            case 14: point(&v,2.18,.5,.5); now=t=2.195; break;
        }
        assert(!finishTap(&v.tap,&v.p,&v.s,t,t,now,v.cursor,clean,focus,pressed));
    }
    v = start();
    v.tap = (TapGate){0};
    gentle(&v,2);
    assert(v.moved && !lift(&v,2.105));
    puts("Tap, motion, hold, edge, bounce, interruption and safety checks passed.");
}
