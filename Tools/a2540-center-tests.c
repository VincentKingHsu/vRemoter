#include "a2540-center.h"
#include <assert.h>
#include <stdio.h>

static int press(CenterPress *c, double t, Position p, int64_t target) {
    assert(!centerChange(c,1,t,p,target,.5,true));
    assert(!centerChange(c,1,t+.03,p,target,.5,true));
    return centerChange(c,0,t+.1,p,target,.5,true);
}
int main(void) {
    CenterPress c={0};
    Position p={50,70};
    assert(!centerChange(&c,0,.1,p,10,.5,true));
    assert(press(&c,1,p,10)==1);
    assert(press(&c,1.23,p,10)==2);
    assert(!centerChange(&c,0,1.34,p,10,.5,true));
    assert(press(&c,1.45,p,10)==1);
    assert(press(&c,2.1,p,10)==1);
    assert(press(&c,2.3,p,11)==1);
    assert(press(&c,2.5,(Position){55,70},11)==1);
    assert(!press(&c,2.615,p,11)); // mechanical bounce
    for (int i=0;i<10;i++) {
        double t=3+i;
        c=(CenterPress){0};
        assert(!centerChange(&c,1,t,p,10,.5,i!=0));
        if (i==1) cancelCenter(&c); // switch, local input or drag
        if (i==2) c=(CenterPress){0}; // Esc
        if (i==3) assert(!centerChange(&c,2,t+.03,p,10,.5,true));
        Position q=i==4 ? (Position){52,72} : p;
        double dt=i==5 ? .004 : i==6 ? .51 : i==7 ? NAN : .1;
        assert(!centerChange(&c,0,t+dt,q,i==8 ? 11 : 10,.5,i!=9));
        assert(!c.down && !c.previous);
    }
    puts("Center passed: single, double, no triple, repeats, timing, motion and interruption.");
    const double durations[]={.1,.54,.64,.7,1.,1.44,1.5,1.75,1.85,2.5,3.4,3.6,9.};
    const int expected[]={1,0,0,CenterRight,CenterRight,CenterRight,0,0,
                          0,0,0,0,0};
    for (unsigned i=0;i<sizeof(expected)/sizeof(*expected);i++) {
        for (int j=0;j<7;j++) {
            c=(CenterPress){0};
            assert(!centerChangeMode(&c,1,1,p,10,.5,j!=1,true));
            if (j==2) cancelCenter(&c);
            Position q=j==3 ? (Position){54,70} : p;
            int act=centerChangeMode(&c,0,1+durations[i],q,j==4 ? 11 : 10,.5,j!=5,j!=6);
            assert(act==(j==0 || (j==6 && !i) ? expected[i] : 0));
            assert(!c.down && (!i || !c.previous));
            assert(!centerChangeMode(&c,0,1+durations[i],p,10,.5,true,true));
        }
    }
    puts("Extended center passed: release-only, guard bands, no fallback, scoped and interrupted holds.");
}
