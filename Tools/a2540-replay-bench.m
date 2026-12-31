// Isolated input and diagnostic cost. No window, hardware or system output.
// Compile like a2540-stop-tests.m with -O2. Redirect stdout to /dev/null so
// old and new builds use the same log destination. Timings go to stderr.
#include <time.h>
#define main simulatorEntry
#include "a2540-simulator.m"
#undef main
@interface ReplayOnly : Simulator
- (void)replay;
@end
@implementation ReplayOnly
- (void)moveIfArmed:(double)arrival { (void)arrival; }
- (void)syncDesktop {}
- (void)refreshTrialState {}
- (void)replay {
    sim=newSimulation();
    desktop=[DesktopTrial new];
    trial=desktop;
    desktop.armed=YES;
    // No device, event source or output. Measure the common input path only.
    const unsigned n=5000;
    for(int run=0;run<4;run++) {
        clock_t start=clock();
        for(unsigned i=0;i<n;i++) @autoreleasepool {
            for(int j=0;j<90;j++) {
                ContactPrefix c={.x=.5+.22*sin(.13*j),.y=.5+.22*cos(.13*j),.state=4,.path=1};
                [self consume:c count:1 time:i*2.+.016*j arrival:i*2.+.016*j];
            }
            [self consume:(ContactPrefix){0} count:0 time:i*2.+1.44 arrival:i*2.+1.44];
        }
        if (run) fprintf(stderr,"%.1f ms / %u strokes\n",1000.*(clock()-start)/CLOCKS_PER_SEC,n);
    }
}
@end
int main(void) {
   @autoreleasepool {
       [NSApplication sharedApplication];
       ReplayOnly *r=[[ReplayOnly alloc] initWithFrame:NSMakeRect(0,0,viewWidth,viewHeight)];
       [r replay];
   }
}
