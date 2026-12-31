// Hardware-free tests using the same touch -> pointer -> wheel -> drag -> tap gates.
#include "a2540-drag.h"
#include "a2540-wheel.h"
#include "a2540-button-hold.h"
#include <assert.h>
#include <stdio.h>

static Simulation sim;
static PointerTest pointer;
static TapGate tap;
static WheelGate wheel;
static DragGate drag;
static Position cursor;
static unsigned presses, lines, moves;

static void reset(void) {
    sim = newSimulation();
    pointerOn(&pointer,0,&sim);
    armTaps(&tap,0);
    drag = (DragGate){.enabled=true};
    wheel = (WheelGate){.enabled=true};
    cursor = (Position){100,100};
    presses = lines = moves = 0;
}

static void point(double x, double y, double elapsed) {
    double t = elapsed+1;
    touchSimulationWithLimit(&sim,(Sample){x,y,t},1,
                             drag.route==DragActive ? dragLimit(&drag) : 5.);
    Position delta = pointerStep(&pointer,&sim,cursor,t,t,true,false);
    int line;
    if (pointer.yieldUntilLift) return;
    pointerActivity(&pointer,t);
    if (drag.route!=DragActive && routeToWheel(&wheel,&tap,&sim,&pointer,cursor,false,&line)) {
        if (line) lines++;
        return;
    }
    DragRoute old = drag.route;
    DragRoute route = dragStep(&drag,&sim,&pointer,cursor,t,false,&delta);
    if (route == DragCancelled) { pointer.yieldUntilLift = true; return; }
    if (route == DragActive || route == DragReady) {
        rejectTap(&tap,"drag");
        if (route == DragActive && old == DragReady) {
            assert(hypot(delta.x,delta.y) >= 6);
            presses++;
        }
    } else {
        delta = filterTapMotion(&tap,&sim,cursor,delta,t,false);
        if (delta.x || delta.y) moves++;
    }
    cursor.x += delta.x;
    cursor.y += delta.y;
    pointer.previous = cursor;
}

static void rest(int count) {
    for (int i=0; i<count; i++) point(.5+(i%2)*.003,.5,i*.02);
}
static bool lift(void) {
    double t = sim.stroke.time+.01;
    dragLift(&drag,t);
    return finishTap(&tap,&pointer,&sim,t,t,t,cursor,true,true,false);
}

static bool retouch(double delay) {
    double elapsed = sim.stroke.time+.01+delay-1;
    liftSimulation(&sim);
    pointerLift(&pointer);
    wheelLift(&wheel);
    for (int i=0;i<6;i++) point(.5,.5,elapsed+.02*i);
    return lift();
}

static void startStick(void) {
    reset();
    drag.textSelection=drag.stick.enabled=true;
}

static void stickAt(double x, double y, int frames) {
    for (int i=0;i<frames;i++) point(.5+x,.5+y,sim.stroke.time-1+.015);
}

static double selectRight(double offset) {
    startStick(); rest(32);
    for (int i=1;i<=12;i++) stickAt(i*offset/12,.001,1);
    double before=cursor.x;
    stickAt(offset,.002,100); // finger stationary for 1.5 seconds
    assert(presses==1 && !moves && !lines && cursor.y==100 && !lift());
    return cursor.x-before;
}

static void checkStick(void) {
    double fine = selectRight(.10), medium = selectRight(.20), fast = selectRight(.30);
    assert(fine>20 && fine<45 && medium>150 && medium<180 && fast>365 && fast<400);
    printf("Stick 1.5s hold, 10/20/30%% offsets: %.0f/%.0f/%.0f pt.\n",fine,medium,fast);
    assert(drag.stick.enabled && !drag.stick.direction && !drag.stick.fraction);

    startStick(); rest(5);
    assert(lift() && !presses && !lines && !moves);
    startStick(); rest(2); stickAt(.10,0,70);
    assert(!presses && moves && cursor.x>100 && !lines && !lift());
    assert(!retouch(.3) && retouch(1.2));
    startStick();
    for(int i=0;i<=70;i++) point(.5+.28*cos(i*.07),.5+.28*sin(i*.07),i*.015);
    assert(lines && !presses && !moves && !lift());
    startStick(); rest(32);
    for(int i=1;i<=16;i++) stickAt(i*.02,0,1);
    for(int i=1;i<=23;i++) stickAt(.32*cos(i*.07),.32*sin(i*.07),1);
    assert(presses==1 && !moves && !lines && !lift());
    // A new stroke must once again move the pointer, even before tap
    // protection expires. Crossing the wheel band must not become a scroll.
    double start=sim.stroke.time-1+.32, endX=cursor.x;
    liftSimulation(&sim); pointerLift(&pointer); wheelLift(&wheel);
    for(int i=0;i<=20;i++) point(.5-i*.015,.5,start+i*.015);
    assert(moves && cursor.x<endX-30 && !lines && presses==1 && !lift());
    puts("Combined mode: swipe, tap, bounce protection, scroll, stick and return to pointer passed.");
    startStick(); rest(32); stickAt(.085,0,1); stickAt(.01,0,20);
    assert(!presses && !moves && !lines && !lift());
    startStick(); rest(32); stickAt(.08,0,3);
    stickAt(.15,.035,50);
    assert(drag.route==DragActive && presses==1 && cursor.y==100 && cursor.x>135);
    Position stopped=cursor;
    stickAt(.025,.015,70);
    assert(drag.stick.direction==StickNeutral && drag.route==DragActive);
    assert(cursor.x==stopped.x && cursor.y==stopped.y);
    stickAt(-.1,0,56);
    assert(cursor.x<stopped.x-14 && cursor.y==stopped.y);
    double fixedX=cursor.x;
    stickAt(-.03,.14,50);
    assert(cursor.y<85 && cursor.x==fixedX);
    stickAt(.01,-.025,8); stickAt(.01,-.15,70);
    assert(cursor.y>102 && cursor.x==fixedX && presses==1 && !moves && !lines && !lift());
    assert(drag.stick.direction==StickNeutral && !drag.stick.lastArrival);

    startStick(); rest(32); stickAt(-.08,0,4);
    Position before=cursor;
    point(.42,.5,sim.stroke.time-1+.11);
    assert(pointer.yieldUntilLift && cursor.x==before.x && presses==1);
    stickAt(-.12,0,10);
    assert(cursor.x==before.x && presses==1 && !lift());
    startStick(); rest(32); stickAt(.09,0,5);
    cursor.x+=5;
    stickAt(.09,0,1);
    assert(pointer.yieldUntilLift && presses==1);
    startStick(); rest(32); stickAt(.08,0,500);
    assert(pointer.yieldUntilLift && presses==1 && !lift());
    startStick(); rest(32); stickAt(.08,0,3);
    Position delta={0};
    assert(dragStep(&drag,&sim,&pointer,cursor,sim.stroke.time,true,&delta)==DragCancelled);
    puts("Stick: centre, hold, all directions, drift, release, takeover and timeout passed.");
}

static void checkTextSelection(void) {
    reset(); rest(32);
    for (int i=0;i<6;i++) point(.55,.5,.64+.02*i);
    assert(!presses && !lift()); // unchanged for general dragging
    reset(); drag.textSelection=true; rest(32);
    for (int i=0;i<30;i++) point(.5+.003*(i%3),.5,.64+.02*i);
    point(.552,.5,1.24);
    point(.5,.5,1.26);
    assert(!presses && !moves && !lift()); // one spike or a resting finger
    assert(drag.textSelection && !drag.horizontal && !drag.shortSlideFrames);
    reset(); drag.textSelection=true; rest(32);
    for (int i=0;i<6;i++) point(.55,.51,.64+.02*i);
    assert(drag.horizontal && presses==1 && !moves && !lines && cursor.y==100);
    for (int i=0;i<35;i++) point(.55+i*.006,.5+.048*sin(i*.4),.76+.02*i);
    assert(cursor.x>135 && cursor.y==100);
    // A deliberate vertical motion can still select the next line; the
    // stored dead zone must never be replayed as a single large jump.
    for (int i=0;i<20;i++) {
        double y=cursor.y;
        point(.76,.54+.006*i,1.46+.02*i);
        assert(fabs(cursor.y-y)<=3);
    }
    assert(cursor.y<93 && !lift() && presses==1);
    reset(); drag.textSelection=true; rest(32);
    for (int i=1;i<=15;i++) point(.51,.5+i*.01,.62+.02*i);
    assert(!drag.horizontal && presses==1 && cursor.y<85 && !lift());
    reset(); drag.textSelection=true; rest(126);
    for (int i=0;i<=10;i++) point(.5+i*.01,.5,2.52+.02*i);
    assert(drag.route==DragActive && presses==1);
    for (int i=137;i<400;i++) point(.60,.5,i*.02);
    assert(sim.down && !sim.blocked && !pointer.yieldUntilLift && drag.route==DragActive);
    point(.60,.5,8.02);
    assert(sim.blocked && pointer.yieldUntilLift && !lift());
    reset(); drag.textSelection=true; rest(170);
    assert(pointer.yieldUntilLift && !presses && !lift());
    reset(); drag.textSelection=true; rest(3); point(.59,.5,.06);
    assert(moves && !presses && !lines && !lift());
    reset(); drag.textSelection=true;
    for (int i=0;i<=50;i++) point(.5+.26*cos(i*.07),.5+.26*sin(i*.07),.015*i);
    assert(lines && !moves && !presses && !lift());
    puts("Text selection passed: short slides, jitter, line changes, time limits and routing.");
}
static void completeStroke(bool expectClick) {
    assert(lift()==expectClick);
    liftSimulation(&sim);
    pointerLift(&pointer);
    wheelLift(&wheel);
    assert(pointer.enabled && !sim.down && !sim.blocked && !tap.candidate && drag.route==DragIdle);
}

static void checkDesktopDay(void) {
    // One uninterrupted session, accelerated timestamps, alternating directions.
    startStick();
    pointer.idleDeadline=backgroundIdleSeconds;
    ButtonHold buttons={0};
    for (unsigned minute=0;minute<1440;minute++) {
        double base=60.*minute;
        int sign=minute%2 ? -1 : 1;
        unsigned moved=moves, scrolled=lines;
        for (int i=0;i<15;i++) point(.5+sign*.015*i,.5,base+i*.015);
        completeStroke(false);
        assert(moves>moved && !pointer.yieldUntilLift && lines==scrolled);
        moved=moves;
        for (int i=0;i<6;i++) point(.5,.5,base+2+i*.015);
        completeStroke(true);
        for (int i=0;i<=70;i++)
            point(.5+.28*cos(i*.07),.5+sign*.28*sin(i*.07),base+4+i*.015);
        completeStroke(false);
        assert(lines>scrolled && moves==moved && presses==minute);
        scrolled=lines;
        for (int i=0;i<42;i++) point(.5,.5,base+7+i*.015);
        for (int i=1;i<=12;i++) stickAt(sign*.2*i/12,0,1);
        stickAt(sign*.2,0,70);
        for (int i=11;i>=0;i--) stickAt(sign*.2*i/12,0,1);
        assert(drag.route==DragActive && drag.stick.direction==StickNeutral);
        completeStroke(false);
        assert(presses==minute+1 && lines==scrolled && moves==moved);
        for (HoldAction action=HoldCopy;action<=HoldPaste;action++) {
            assert(!holdChange(&buttons,action,1,base+11+2*action,true));
            assert(holdChange(&buttons,action,0,base+12+2*action,true)==action);
        }
        assert(!buttons.pressed && !buttons.pending && pointerAllowed(&pointer,base+60,true));
    }
    puts("Desktop replay passed: 1440 simulated minutes, 5760 contacts, 2880 button pairs.");
}

int main(void) {
    checkDesktopDay();
    checkStick();
    checkTextSelection();
    reset(); rest(5);
    assert(lift() && !moves && !presses && !lines);
    reset(); rest(48);
    assert(drag.route==DragReady && !lift() && !moves && !presses && !lines);
    reset(); rest(32); point(.54,.5,.64); point(.5,.5,.66);
    assert(!lift() && !presses && !moves);
    reset(); rest(125); point(.6,.5,2.5);
    assert(pointer.yieldUntilLift && !presses && !lift());
    reset(); rest(4); point(.58,.5,.08);
    for (int i=5;i<=40;i++) point(.58,.5,i*.02);
    point(.7,.5,.82);
    assert(!lift() && moves && !presses && !lines);
    reset(); rest(32);
    for (int i=1;i<=12;i++) point(.5+.035*i,.5,.62+i*.02);
    assert(drag.route==DragActive && !moves && !lines && presses==1 && cursor.x>150);
    assert(!lift() && drag.route==DragIdle);
    assert(!retouch(.3) && presses==1 && !moves && !lines);
    assert(retouch(1.1) && presses==1);
    reset(); rest(32); point(.61,.5,.80);
    assert(drag.route==DragCancelled && !presses && !lift());
    reset(); rest(32); cursor.x+=.8; point(.6,.5,.64);
    assert(drag.route==DragCancelled && !presses && !lift());
    reset(); drag.notBefore=1.10; rest(32); point(.6,.5,.64);
    assert(!presses && !lift() && moves);
    reset(); drag.enabled=false; rest(32); point(.6,.5,.64);
    assert(!presses && !lift() && moves);
    reset();
    for (int i=0;i<=32;i++) point(.76,.5,.02*i);
    point(.66,.5,.66);
    assert(moves && !presses && !lift());
    reset();
    for (int i=0;i<=80;i++) point(.5+.41*cos(.075*i),.5+.41*sin(.075*i),i*.015);
    assert(lines && !moves && !presses && !lift());
    assert(!retouch(.32) && !moves && !presses);
    assert(retouch(1.1) && !presses);
    for (int direction=-1;direction<=1;direction+=2) {
        reset();
        for (int i=0;i<=80;i++) {
            double angle=direction*i*.075, r=.25-.045*sin(2*angle);
            point(.5+r*cos(angle),.5+r*sin(angle),i*.015);
        }
        assert(lines && !moves && !presses && !lift());
        assert(!retouch(.3) && !moves && !presses);
    }
    reset(); // centre dwell still owns a drag across the entire wheel band
    for (int i=0;i<=32;i++) point(.69,.5,.02*i);
    for (int i=1;i<=12;i++) point(.69+i*.02,.5,.64+.02*i);
    assert(drag.route==DragActive && presses==1 && !lines && !moves && !lift());
    reset(); rest(3); point(.6,.5,.06); point(.7,.5,.08);
    assert(!lift() && moves && !lines && !presses);
    assert(!retouch(.46) && !retouch(.12) && retouch(1.1));
    reset(); point(.9,.5,0); point(.78,.5,.02); point(.66,.5,.04);
    for (int i=3;i<=34;i++) point(.5,.5,.02*i);
    point(.62,.5,.70);
    assert(moves && !presses && !lines && !lift());
    reset(); rest(32);
    Position delta = {0};
    assert(dragStep(&drag,&sim,&pointer,cursor,1.62,true,&delta)==DragCancelled);
    reset(); rest(32); point(.62,.5,.64);
    cancelSimulation(&sim,"lost");
    assert(dragStep(&drag,&sim,&pointer,cursor,1.66,false,&delta)==DragCancelled);
    puts("Drag tests passed: dwell, travel, cooldown, exclusive routes and interruptions.");
}
