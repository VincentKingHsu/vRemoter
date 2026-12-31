#include "a2540-object-drag.h"
#include <assert.h>
#include <stdio.h>

static const Position origin={300,200};
static bool step(ObjectDrag *d, Simulation *s, double t, double x, double y, Position *out) {
    touchSimulationWithLimit(s,(Sample){x,y,t},15,8.);
    return objectStep(d,s,origin,t,out);
}

static ObjectDrag dwell(Simulation *s, double at, double x, bool move) {
    *s=newSimulation();
    PointerTest p={.enabled=true};
    DragGate g={.enabled=true,.textSelection=true,.stick={.enabled=true}};
    for (int j=0;j<=29;j++) {
        double time=at-.58+.02*j;
        touchSimulation(s,(Sample){x+(move ? .004*j : 0),.5,time},15);
        Position v=pointerStep(&p,s,origin,time,time,true,false);
        dragStep(&g,s,&p,origin,time,false,&v);
    }
    assert(!prepareObject(&g,0,99,at).phase);
    assert(!prepareObject(&g,4,0,at).phase);
    return prepareObject(&g,4,99,at);
}
int main(void) {
    Position v;
    Simulation s;
    assert(!dwell(&s,1.98,.74,false).phase);
    assert(!dwell(&s,1.98,.5,true).phase);
    ObjectDrag d=dwell(&s,1.98,.5,false);
    assert(d.phase==ObjectTracking);
    d.expires=1.99;
    assert(!step(&d,&s,2.,.5,.5,&v));
    d=dwell(&s,1.98,.5,false);
    for(int i=0;i<12;i++) {
        assert(step(&d,&s,2+.02*i,.5+(i%2)*.03,.5,&v));
        assert(!v.x && !v.y && d.phase==ObjectTracking);
    }
    assert(step(&d,&s,2.24,.6,.5,&v) && d.phase==ObjectTracking);
    assert(step(&d,&s,2.26,.4,.5,&v) && d.phase==ObjectTracking);
    assert((!objectStep(&d,&s,(Position){310,200},2.27,&v)));
    liftSimulation(&s);
    assert(!objectStep(&d,&s,origin,2.3,&v));
    for (int sx=-1;sx<=1;sx++) for(int sy=-1;sy<=1;sy++) {
        if (!sx && !sy) continue;
        d=dwell(&s,2.08,.5,false);
        for(int i=0;i<5;i++) {
            assert(step(&d,&s,2.1+i*.02,.5+.04*sx*i,.5-.04*sy*i,&v));
            if (i<3) assert(d.phase==ObjectTracking && !v.x && !v.y);
            if (i==3) assert(d.phase==ObjectLive && hypot(v.x,v.y)>=6.);
        }
        double travel=0;
        for(int i=0;i<50;i++) {
            assert(step(&d,&s,2.2+.02*i,.5+.23*sx,.5-.23*sy,&v));
            assert(sx*v.x>=0 && sy*v.y>=0 && hypot(v.x,v.y)<=27);
            travel+=hypot(v.x,v.y);
        }
        assert(travel>200);
        assert(step(&d,&s,3.2,.5,.5,&v) && !v.x && !v.y && d.speed==0);
        assert(step(&d,&s,3.22,.5-.21*sx,.5+.21*sy,&v) && sx*v.x+sy*v.y<0);
        assert(!step(&d,&s,3.34,.5,.5,&v));
        d=(ObjectDrag){0};
        assert(!d.phase && !step(&d,&s,3.42,.5,.5,&v));
    }
    puts("Object drag passed: dwell, timeout, takeover, rim, noise, eight directions, brake, reverse, loss and lift.");
}
