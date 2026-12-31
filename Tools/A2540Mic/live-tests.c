// No HAL session or bluetooth device is used by this test.
#include "live-output.h"
#include <assert.h>
static LiveWriter w;
int main(void) {
    AudioBufferList interleaved={0};
    float out[1024],pre[960];
    interleaved.mNumberBuffers=1;
    interleaved.mBuffers[0]=(AudioBuffer){2,sizeof out,out};
    w.port.id=77;
    for (int j=0;j<960;j++) pre[j]=1.6*sin(2*M_PI*620*j/48000);
    assert(!livePush(&w,1,pre,960));
    assert(!liveArm(&w,3,1) && !liveArm(&w,1,5) && liveArm(&w,1,3));
    assert(livePush(&w,1,pre,960));
    liveRender(77,NULL,NULL,NULL,&interleaved,NULL,&w);
    for (int j=0;j<512;j++) assert(out[2*j]==out[2*j+1] && fabs(out[2*j])<.8);
    assert(w.takes[0].audible>400 && w.takes[0].read==512);
    liveMute(&w,1);
    assert(!livePush(&w,1,pre,960));
    liveRender(77,NULL,NULL,NULL,&interleaved,NULL,&w);
    for (int j=0;j<1024;j++) assert(out[j]==0);
    assert(w.takes[0].read==512 && w.takes[0].quietHost);
    assert(liveArm(&w,2,3));
    liveMute(&w,1);
    assert(w.active==2 && !livePush(&w,1,pre,960));
    liveRender(77,NULL,NULL,NULL,&interleaved,NULL,&w);
    for (int j=0;j<1024;j++) assert(out[j]==0);
    assert(livePush(&w,2,pre,960));
    AudioBufferList *planar=calloc(1,sizeof(AudioBufferList)+sizeof(AudioBuffer));
    float a[960],b[960];
    planar->mNumberBuffers=2;
    planar->mBuffers[0]=(AudioBuffer){1,sizeof a,a};
    planar->mBuffers[1]=(AudioBuffer){1,sizeof b,b};
    liveRender(77,NULL,NULL,NULL,planar,NULL,&w);
    assert(!memcmp(a,b,sizeof a) && w.takes[1].read==960);
    w.endHost[1]=0;
    liveRender(77,NULL,NULL,NULL,planar,NULL,&w);
    for (int j=0;j<960;j++) assert(!a[j] && !b[j]);
    assert(!w.active);
    free(planar);
    memset(&w,0,sizeof w);
    assert(liveArm(&w,1,3));
    for (int j=0;j<7;j++) assert(livePush(&w,1,pre,960));
    assert(!livePush(&w,1,pre,960) && !w.active && w.fault);
    memset(&w,0,sizeof w);
    assert(liveArm(&w,1,3));
    pre[45]=NAN;
    assert(!livePush(&w,1,pre,960) && !w.active && w.fault);
    memset(&w,0,sizeof w);
    assert(liveArm(&w,1,3));
    liveRender(78,NULL,NULL,NULL,&interleaved,NULL,&w);
    assert(w.fault && !w.active);
    puts("PASS gated stereo, first release with backlog, isolation, stale timer, deadline, clipping, overflow, NaN, device mismatch.");
}
