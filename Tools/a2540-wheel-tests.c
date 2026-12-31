// Hardware-free integration of the pointer, tap and ring arbitration paths.
#include "a2540-wheel.h"
#include <assert.h>
#include <stdio.h>

typedef struct {
    Simulation sim;
    PointerTest pointer;
    TapGate tap;
    WheelGate wheel;
    Position cursor;
    double t;
    unsigned moves, clicks, up, down;
} Test;

static void start(Test *a) {
    *a = (Test){.sim=newSimulation(), .cursor={320,240}, .t=2};
    pointerOn(&a->pointer,1,&a->sim);
    armTaps(&a->tap,1);
    a->wheel.enabled = true;
}

static void sample(Test *a,double x,double y,bool busy) {
    a->t += .015;
    touchSimulation(&a->sim,(Sample){x,y,a->t},1);
    Position d = pointerStep(&a->pointer,&a->sim,a->cursor,a->t,a->t,true,false);
    int line;
    if (routeToWheel(&a->wheel,&a->tap,&a->sim,&a->pointer,a->cursor,busy,&line)) {
        assert(line >= -1 && line <= 1);
        if (line < 0) a->down++;
        if (line > 0) a->up++;
        return;
    }
    if (a->pointer.yieldUntilLift) return;
    d = filterTapMotion(&a->tap,&a->sim,a->cursor,d,a->t,busy);
    if (d.x || d.y) {
        a->moves++;
        a->cursor.x += d.x;
        a->cursor.y += d.y;
        a->pointer.previous = a->cursor;
    }
}

static void lift(Test *a) {
    double t = a->t+.015;
    if (finishTap(&a->tap,&a->pointer,&a->sim,t,t,t,a->cursor,true,true,false)) a->clicks++;
    wheelLift(&a->wheel);
    pointerLift(&a->pointer);
    liftSimulation(&a->sim);
    a->t += .65;
}

static void arc(Test *a,double from,double degrees,int n) {
    for (int i=0;i<=n;i++) {
        double angle = (from+degrees*i/n)*acos(-1.)/180;
        double r = .415 + .012*sin(3*angle);
        sample(a,.5+r*cos(angle),.5+r*sin(angle),false);
    }
}

static void quiet(Test *a) {
    lift(a);
    assert(!a->moves && !a->clicks && !a->up && !a->down);
}

static void checkWiderRing(void) {
    Test a;
    unsigned fullTurns = 0;
    for (int direction=-1; direction<=1; direction+=2) {
        for (int r=23; r<=45; r+=2) {
            for (int startAt=0; startAt<360; startAt+=45) {
                start(&a);
                for (int i=0;i<=120;i++) {
                    double phase = i*acos(-1.)/60;
                    double angle = startAt*acos(-1.)/180 + direction*phase;
                    // Both the first quarter and the locked orbit can dip
                    // inside the start radius as the finger drifts inward.
                    double radius = r*.01 - .042*sin(2*phase);
                    sample(&a,.5+radius*cos(angle),.5+radius*sin(angle),false);
                }
                assert(a.wheel.route==WheelActive);
                lift(&a);
                assert(!a.moves && !a.clicks);
                assert((direction>0 ? a.up : a.down)>=16);
                assert(!(direction>0 ? a.down : a.up));
                fullTurns++;
            }
        }
    }
    printf("Wider ring: %u uneven turns in both directions, zero moves/clicks.\n",fullTurns);
    for (int sign=-1; sign<=1; sign+=2) {
        start(&a);
        for (int i=0;i<=12;i++) {
            double angle = sign*i*acos(-1.)/72; // 30 degree brush
            sample(&a,.5+.25*cos(angle),.5+.25*sin(angle),false);
        }
        quiet(&a);
        start(&a);
        for (int i=0;i<=10;i++) sample(&a,.76+sign*.012*i,.5,false);
        lift(&a);
        assert(a.moves && !a.clicks && !a.up && !a.down);
    }
    start(&a);
    for (int i=0;i<=8;i++) sample(&a,.5,.75,false);
    quiet(&a); // no tap from an aborted turn
    start(&a);
    for (int i=0;i<=60;i++) sample(&a,.26+.008*i,.72,false);
    quiet(&a); // straight chord spans more than 90 degrees
    start(&a);
    for (int i=0;i<=90;i++) {
        double angle = i*acos(-1.)/45;
        sample(&a,.5+.19*cos(angle),.5+.19*sin(angle),false);
    }
    lift(&a);
    assert(a.moves && !a.clicks && !a.up && !a.down);
    start(&a);
    for (int i=0;i<=30;i++) {
        double angle = i*acos(-1.)/60;
        sample(&a,.5+.25*cos(angle),.5+.25*sin(angle),false);
    }
    unsigned up = a.up;
    assert(up);
    sample(&a,.5,.70,false);
    sample(&a,.5,.66,false);
    assert(a.wheel.route==WheelCancelled);
    arc(&a,90,120,40);
    lift(&a);
    assert(a.up==up && !a.down && !a.moves && !a.clicks);
}
int main(void) {
    checkWiderRing();
    Test a;
    start(&a);
    arc(&a,90,-360,90);
    assert(a.down >= 16 && a.down <= 18 && !a.up && !a.moves && !a.clicks);
    lift(&a);
    arc(&a,90,360,90);
    lift(&a);
    assert(a.up == a.down && !a.moves && !a.clicks);
    printf("One revolution each (synthetic): down=%u up=%u, zero moves/clicks.\n",a.down,a.up);
    for (int j=0;j<7;j++) sample(&a,.5+.002*j,.5,false);
    lift(&a);
    assert(a.clicks == 1 && !a.moves);
    start(&a);
    arc(&a,170,35,9);
    quiet(&a);
    start(&a);
    arc(&a,-170,-33,8);
    arc(&a,-203,25,6);
    quiet(&a);
    start(&a);
    arc(&a,90,0,10); // outer tap must never click
    quiet(&a);
    start(&a);
    for (int j=0;j<=25;j++) sample(&a,.24+j*.02,.86,false);
    quiet(&a); // straight chord
    start(&a);
    for (int j=0;j<=40;j++) sample(&a,.1+.02*j,.5,false);
    lift(&a);
    assert(a.moves && !a.clicks && !a.up && !a.down);
    start(&a);
    for (int j=0;j<=20;j++) sample(&a,.5+.02*j,.5,false);
    arc(&a,0,120,30);
    lift(&a);
    assert(a.moves && !a.clicks && !a.up && !a.down);
    start(&a);
    arc(&a,90,-100,25);
    unsigned down = a.down;
    arc(&a,-10,10,5);
    assert(down && a.down==down && !a.up);
    arc(&a,0,110,30);
    assert(a.up && !a.moves && !a.clicks);
    unsigned up = a.up;
    sample(&a,.4,.7,false); // cross inward after locking rotation
    sample(&a,.5,.55,false);
    lift(&a);
    assert(a.up == up && a.down == down && !a.moves && !a.clicks);
    for (int i=0;i<8;i++) {
        start(&a);
        arc(&a,0,30,8);
        switch (i) {
            case 0: a.cursor.x += 5; break;
            case 1: a.t += .12; break;
            case 2: sample(&a,.85,.71,true); break;
            case 3: pointerOff(&a.pointer); break;
            case 4: cancelSimulation(&a.sim,"ambiguous"); break;
            case 5: a.pointer.yieldUntilLift = true; break;
            case 6: a.t += 91; break;
            case 7: sample(&a,NAN,.5,false); break;
        }
        arc(&a,30,180,48);
        quiet(&a);
    }
    start(&a);
    a.wheel.enabled = false;
    arc(&a,90,-180,45);
    lift(&a);
    assert(a.moves && !a.clicks && !a.up && !a.down);
    puts("Wheel arbitration, reversals, release, focus/timeout and input guards passed.");
}
