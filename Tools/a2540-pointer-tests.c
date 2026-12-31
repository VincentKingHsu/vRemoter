// Pure C. No device access or system cursor calls.
// xcrun clang -std=c11 -Wall -Wextra Tools/a2540-pointer-tests.c -o "$dir/test" && "$dir/test"
#include "a2540-pointer.h"
#include <assert.h>
#include <stdio.h>

static bool idle(Position d) {
    return d.x == 0 && d.y == 0;
}

static void horizontal(Simulation *s, unsigned i) {
    touchSimulation(s, (Sample){.1 + .02*i,.5,.016*i}, 7);
}

int main(void) {
    Simulation s = newSimulation();
    PointerTest p = {0};
    Position pos = {300,300};
    horizontal(&s,0);
    assert(idle(pointerStep(&p,&s,pos,1,1,true,false)) && !p.enabled);
    pointerOn(&p,1,&s); // touching when enabled
    horizontal(&s,1);
    assert(idle(pointerStep(&p,&s,pos,1,1,true,false)) && p.yieldUntilLift);
    liftSimulation(&s);
    pointerLift(&p);
    assert(p.enabled && !p.yieldUntilLift);

    // Preview clips almost immediately. The physical delta calculation
    // must still follow the full stroke without copying canvas positions.
    s.motion.cursor = (Position){boardWidth-1,100};
    for (unsigned i=0;i<=40;i++) {
        horizontal(&s,i);
        double now = 2+.016*i;
        Position d = pointerStep(&p,&s,pos,now,now,true,false);
        if (!i) assert(idle(d));
        assert(d.x >= 0 && d.y == 0 && d.x < 10);
        pos.x += d.x;
        p.previous = pos; // fake cursor readback
    }
    assert(s.motion.clipped && pos.x > 430 && pos.x < 490);
    printf("Simulated 80%% swipe: %.0f pt beyond preview edge.\n",pos.x-300);
    liftSimulation(&s);
    pointerLift(&p);
    touchSimulation(&s,(Sample){.5,.3,4},3);
    assert(idle(pointerStep(&p,&s,pos,4,4,true,false)));
    touchSimulation(&s,(Sample){.5,.4,4.016},3);
    Position up = pointerStep(&p,&s,pos,4.016,4.016,true,false);
    assert(up.y < 0 && up.x == 0);
    pointerOff(&p);
    touchSimulation(&s,(Sample){.5,.5,4.032},3);
    assert(idle(pointerStep(&p,&s,pos,4.032,4.032,true,false)));

    for (unsigned trial=0;trial<12;trial++) {
        s = newSimulation();
        pointerOn(&p,10,&s);
        horizontal(&s,0);
        assert(idle(pointerStep(&p,&s,pos,10,10,true,false)));
        double now = 10.016, arrival = now;
        Position current = pos;
        bool active = true, pressed = false;
        horizontal(&s,1);
        switch (trial) {
            case 0: active = false; break;
            case 1: arrival = now = 10 + pointerSeconds; break;
            case 2: pressed = true; break;
            case 3: current.x -= 5; break; // trackpad takes over
            case 4: arrival = 9.99; break; // queued before switch
            case 5: now += .2; break;       // stale delivery
            case 6: cancelSimulation(&s,"ambiguous"); break;
            case 7: touchSimulation(&s,(Sample){NAN,.5,.032},7); break;
            case 8: horizontal(&s,2); break; // missing sample
            case 9: current.x = NAN; break;
            case 10: pointerOff(&p); break; // disconnect / stop
            case 11: touchSimulation(&s,(Sample){.13,.5,.032},9); break;
        }
        assert(idle(pointerStep(&p,&s,current,arrival,now,active,pressed)));
        if (trial < 2 || trial == 10) assert(!p.enabled);
        else assert(p.enabled && p.yieldUntilLift);
        assert(idle(pointerStep(&p,&s,pos,now,now,true,false)));
    }
    puts("Pointer guard tests passed. No system output.");
    s=newSimulation();
    pointerOn(&p,10,&s);
    pointerActivity(&p,50);
    assert(!pointerAllowed(&p,100,true)); // ordinary fixture still expires
    pointerOn(&p,10,&s);
    p.idleDeadline=10+backgroundIdleSeconds;
    for (int i=1;i<=1440;i++) {
        double time=10+60*i;
        assert(pointerAllowed(&p,time,true) && !pointerAllowed(&p,time,false));
        pointerActivity(&p,time);
        pointerLift(&p);
        assert(pointerDeadline(&p)==time+backgroundIdleSeconds);
    }
    double limit=pointerDeadline(&p);
    assert(pointerAllowed(&p,limit-.001,true));
    pointerActivity(&p,limit);
    pointerActivity(&p,limit+1);
    assert(pointerDeadline(&p)==limit && !pointerAllowed(&p,limit,true));
    pointerOff(&p);
    assert(!p.idleDeadline && !p.enabled);
    puts("Desktop clock passed: simulated 24 hours, idle lockout, normal 90s limit.");
}
