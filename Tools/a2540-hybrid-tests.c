#include "a2540-hybrid.h"
#include "a2540-drag.h"
#include "a2540-wheel.h"
#include <assert.h>
#include <stdio.h>

static Simulation sim;
static PointerTest pointer;
static WheelGate wheel;
static DragGate drag;
static TapGate tap;
static HybridMotion hybrid;
static Position pos;
static double now;
static int scrolls;

static void reset(void) {
    sim=newSimulation();
    pointerOn(&pointer,1,&sim);
    wheel=(WheelGate){.enabled=true};
    drag=(DragGate){.enabled=true,.textSelection=true,.stick={.enabled=true}};
    tap=(TapGate){0};
    hybrid=(HybridMotion){0};
    pos=(Position){0};
    now=2;
    scrolls=0;
}
static void point(double x,double y) {
    now+=.015;
    touchSimulationWithLimit(&sim,(Sample){.5+x,.5-y,now},1,8);
    Position d=pointerStep(&pointer,&sim,pos,now,now,true,false);
    int line;
    if (drag.route!=DragActive && routeToWheel(&wheel,&tap,&sim,&pointer,pos,false,&line)) {
        if (line) scrolls++;
        return;
    }
    DragRoute route=dragStep(&drag,&sim,&pointer,pos,now,false,&d);
    if (route!=DragPointer) return;
    d=hybridStep(&hybrid,&sim,now,d,wheel.rimStart);
    assert(isfinite(d.x) && hypot(d.x,d.y)<=40);
    pos.x+=d.x; pos.y+=d.y;
    pointer.previous=pos;
}
static void slide(double x,double y,int n) {
    for (int i=0;i<=n;i++) point(x*i/n,y*i/n);
}
static void hold(double x,double y,int n) {
    for (int i=0;i<n;i++) point(x,y);
}
int main(void) {
    reset(); slide(.28,0,50);
    assert(pos.x==pointer.sent.x && pos.y==0);
    double fine=pos.x;
    reset(); slide(.28,0,6);
    assert(pos.x>fine*1.6);
    printf("Hybrid slow/fast 28%%: %.0f/%.0f pt.\n",fine,pos.x);
    reset(); slide(.30,0,25); hold(.30,0,70);
    assert(hybrid.route==HybridRelative && pos.x<100);
    reset(); slide(.4,0,17); hold(.4,0,5);
    assert(hybrid.route==HybridWaiting);
    hold(.4,0,12);
    assert(hybrid.route==HybridCruise);
    double before=pos.x;
    hold(.4,0,100);
    printf("Hybrid 80%% radius 1.5s: %.0f pt.\n",pos.x-before);
    assert(pos.x-before>880 && pos.x-before<920 && !pos.y && !scrolls);
    for (int i=1;i<=35;i++) point(.4*cos(i*.045),.4*sin(i*.045));
    assert(pos.y>100 && !scrolls && hybrid.route==HybridCruise);
    point(0,.19);
    Position stopped=pos;
    point(0,.04); hold(0,0,12);
    assert(hybrid.route==HybridRelative && pos.x==stopped.x && pos.y==stopped.y);
    reset(); slide(-.46,0,24); hold(-.46,0,180);
    assert(pos.x< -3000 && pos.y==0 && hybrid.rate<=1200);
    liftSimulation(&sim);
    Position last=hybridStep(&hybrid,&sim,now+.01,(Position){2,2},false);
    assert(!last.x && !last.y && hybrid.route==HybridRelative);
    reset(); slide(.30,-.30,20); hold(.30,-.30,60);
    assert(hybrid.route==HybridCruise && pos.x>300 && fabs(pos.x+pos.y)<=1);
    now+=.12; stopped=pos; point(.30,-.30);
    assert(pos.x==stopped.x && pos.y==stopped.y && hybrid.route!=HybridCruise);
    reset(); hold(0,0,45); slide(.42,0,20); hold(.42,0,60);
    assert(drag.route==DragActive && hybrid.route==HybridRelative && !scrolls);
    reset();
    for (int i=0;i<100;i++) point(.38*cos(.07*i),.38*sin(.07*i));
    assert(scrolls && hybrid.route==HybridRelative && !pos.x && !pos.y);
    reset(); hold(.38,0,90);
    assert(!scrolls && !pos.x && hybrid.route==HybridRelative);
    puts("Hybrid passed: limits, dwell, steering, braking, stale input, lift, drag and scroll.");
}
