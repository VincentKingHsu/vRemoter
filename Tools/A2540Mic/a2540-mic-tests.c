// Synthetic data only. No hardware, playback, file or network access.
#include "a2540-mic-codec.h"
#include "a2540-mic-frames.h"
#include "a2540-mic-pklg.h"
#include "a2540-mic-quality.h"
#include <assert.h>

static void sideQualityTest(void) {
    float pcm[micSamples],buf[micSamples*4]={0};
    int16_t dry[micSamples*4],wet[micSamples*4];
    unsigned n=0;
    SideLevel q={0};
    for (unsigned i=0;i<micSamples;i++) pcm[i]=1.2*sin(2*acos(-1.)*650*i/micRate);
    assert(sideAppend(buf,&n,&q,pcm,micSamples,0));
    assert(sideAppend(buf,&n,&q,pcm,micSamples,2));
    assert(n==4*micSamples && q.padded==2*micSamples && q.discontinuities==1);
    assert(buf[3*micSamples]==0 && buf[micSamples-1]==0);
    sideRender(buf,n,&q,dry,wet);
    assert(q.full && q.peak>1.18 && q.processedPeak<.795 && q.processedPeak>.79);
    assert(!wet[0] && !wet[n-1]);
    for(unsigned i=0;i<n;i++) assert(buf[i]==0);
    printf("PASS float level control, gap fades and silence, peak %.3f -> %.3f\n",q.peak,q.processedPeak);
}

static void gotVoice(void *ctx,const uint8_t *bytes,size_t size,double stamp) {
    unsigned *seen=ctx;
    MicPacket hit;
    assert(micParse(bytes,size,&hit) && hit.length==93);
    assert(hit.seq==(uint16_t)(*seen+65534) && stamp>=1);
    (*seen)++;
}

static size_t addACL(uint8_t *dest,unsigned us,uint16_t flags,const uint8_t *body,size_t count) {
    memset(dest,0,17);
    dest[3]=(uint8_t)(13+count); dest[7]=1;
    dest[9]=us>>16; dest[10]=us>>8; dest[11]=us;
    dest[12]=3; dest[13]=flags; dest[14]=flags>>8; dest[15]=count;
    memcpy(dest+17,body,count);
    return 17+count;
}

typedef struct {
    AudioConverterRef decoder;
    MicMetrics metrics;
} SyntheticVoice;

static void silentFrame(void *ctx,const uint8_t *value,size_t size,double stamp) {
    SyntheticVoice *test=ctx;
    MicPacket packet;
    int16_t pcm[micSamples];
    unsigned count=0;
    assert(micParse(value,size,&packet) && micSequence(&test->metrics,packet.seq,stamp));
    assert(!micDecode(test->decoder,packet,pcm,!test->metrics.good,&count));
    micLevel(&test->metrics,pcm,count);
}

static void packetDecodeTest(void) {
    SyntheticVoice test={0};
    assert(!micConverter(&test.decoder,false));
    PKStream s={0};
    uint8_t row[180],pdu[107]={103,0,4,0,0x1b,42,0,0,0,0,0,93,0xb8,0xff,0xfe};
    for (int i=0;i<250;i++) {
        uint16_t seq=(uint16_t)(65534+i);
        pdu[9]=seq; pdu[10]=seq>>8;
        unsigned us=i%50*20000;
        size_t n=addACL(row,us,0x2002,pdu,i%2?107:65);
        row[7]=1+i/50;
        if (!(i%2)) {
            size_t next=addACL(row+n,us,0x1002,pdu+65,42);
            row[n+7]=1+i/50;
            n+=next;
        }
        assert(pkFeed(&s,row,n,silentFrame,&test));
    }
    assert(s.records==375 && s.reassembled==125 && s.accepted==250);
    assert(test.metrics.good==250 && !test.metrics.missing && test.metrics.peak<0.001);
    printf("PASS synthetic PKLG silence: %u decoded, %u samples.\n",test.metrics.good,test.metrics.samples);
    AudioConverterDispose(test.decoder);
}

static void feedSyntheticRow(PKText *text,unsigned *seen,const char *kind,const char *dir,
                             uint16_t flags,const uint8_t *bytes,size_t size,double stamp) {
    uint8_t raw[140];
    size_t n=addACL(raw,0,flags,bytes,size);
    char line[512];
    size_t end=snprintf(line,sizeof line,"Nov 14 22:13:20.000\t%s\t%s\t",kind,dir);
    for (size_t j=13;j<n;j++)
        end+=snprintf(line+end,sizeof line-end,"%02X%c",raw[j],j==n-1?'\t':' ');
    line[end++]='\n';
    assert(pkTextFeed(text,(uint8_t *)line,end,stamp,gotVoice,seen));
}

static void splitTextTest(void) {
    PKText t={0};
    unsigned seen=0;
    uint8_t pdu[107]={103,0,4,0,0x1b,42,0,0,0,0,0,93,0xb8,0xff,0xfe};
    const unsigned sizes[]={27,36,51,64,65,72,94};
    for (unsigned i=0;i<115;i++) {
        uint16_t seq=(uint16_t)(65534+i);
        pdu[9]=seq; pdu[10]=seq>>8;
        unsigned k=sizes[i%7];
        feedSyntheticRow(&t,&seen,"L2CAP Receive","RECV",0x2002,pdu,k,1+i*.02);
        feedSyntheticRow(&t,&seen,"ACL Receive","RECV",0x1002,pdu+k,107-k,1+i*.02+.001);
    }
    assert(seen==115 && t.stream.accepted==115 && !t.stream.unmatched);
    assert(t.stream.reassembled==115 && t.known==115 && t.l2cap==115);
    assert(t.stream.continuations==115 && !t.stream.otherSplit && !t.stream.shortValue);
    t=(PKText){0};
    feedSyntheticRow(&t,&seen,"L2CAP Receive","SEND",0x2002,pdu,65,4);
    feedSyntheticRow(&t,&seen,"ACL Receive","RECV",0x1002,pdu+65,42,4);
    pdu[2]=5;
    feedSyntheticRow(&t,&seen,"L2CAP Receive","RECV",0x2002,pdu,65,4);
    feedSyntheticRow(&t,&seen,"ACL Receive","RECV",0x1002,pdu+65,42,4);
    pdu[2]=4;
    feedSyntheticRow(&t,&seen,"L2CAP Receive","RECV",0x2002,pdu,65,4);
    feedSyntheticRow(&t,&seen,"ACL Receive","RECV",0x1003,pdu+65,42,4);
    feedSyntheticRow(&t,&seen,"ACL Receive","RECV",0x1002,pdu+65,42,5);
    assert(t.stream.unmatched==4 && !t.stream.candidates && seen==115);
    assert(t.stream.expired==1 && t.stream.broken==1);
    feedSyntheticRow(&t,&seen,"L2CAP Receive","RECV",0x2002,pdu,65,5.01);
    feedSyntheticRow(&t,&seen,"L2CAP Receive","RECV",0x2002,pdu,65,5.02);
    feedSyntheticRow(&t,&seen,"ACL Receive","RECV",0x1002,pdu+64,43,5.03);
    assert(t.stream.replaced==1 && t.stream.overshot==1 && t.stream.broken==3);
    assert(!t.stream.candidates && seen==115);
    t=(PKText){0};
    pdu[0]=23;
    feedSyntheticRow(&t,&seen,"ATT Receive","RECV",0x2002,pdu,27,6);
    pdu[0]=63;
    feedSyntheticRow(&t,&seen,"ATT Receive","RECV",0x2002,pdu,67,6);
    pdu[0]=160;
    feedSyntheticRow(&t,&seen,"L2CAP Receive","RECV",0x2002,pdu,65,6);
    feedSyntheticRow(&t,&seen,"Other","RECV",0x2002,pdu,107,6);
    assert(t.stream.shortValue==1 && t.stream.midValue==1 && t.stream.longValue==1);
    assert(t.stream.otherSplit==1 && t.otherSize==1 && !t.stream.candidates);
    puts("PASS 115 L2CAP/ACL pairs, direction, CID, handle and timeout checks.");
}

static void packetTests(void) {
    uint8_t raw[1024],pdu[107]={103,0,4,0,0x1b,42,0,0,0,0,0,93,0xb8,0xff,0xfe};
    unsigned seen=0;
    for (unsigned k=7;k<107;k++) {
        size_t len=0;
        for (unsigned i=0;i<4;i++) {
            uint16_t seq=(uint16_t)(65534+i);
            pdu[9]=seq; pdu[10]=seq>>8;
            unsigned base=i*20000;
            if (i==1) {
                len+=addACL(raw+len,base,0x2002,pdu,k);
                len+=addACL(raw+len,base,0x1003,pdu+k,107-k);
                len+=addACL(raw+len,base,0x1002,pdu+k,107-k);
            } else len+=addACL(raw+len,base,0x2002,pdu,107);
        }
        for (size_t chunk=1;chunk<=len;chunk+=chunk==1?1:19) {
            PKStream s={0};
            seen=0;
            for (size_t off=0;off<len;off+=chunk)
                assert(pkFeed(&s,raw+off,chunk<len-off?chunk:len-off,gotVoice,&seen));
            assert(!s.used && seen==4 && s.accepted==4 && s.reassembled==1 && s.unmatched==1);
        }
    }
    PKStream s={0};
    size_t n=addACL(raw,0,0x2002,pdu,65);
    n+=addACL(raw+n,300000,0x1002,pdu+65,42);
    assert(pkFeed(&s,raw,n,gotVoice,&seen) && s.broken && !s.candidates);
    n=addACL(raw,0,0x2002,pdu,107);
    raw[12]=2;
    assert(pkFeed(&s,raw,n,gotVoice,&seen) && !s.candidates);
    memset(raw,0,sizeof raw);
    raw[2]=2; raw[12]=3;
    assert(pkFeed(&s,raw,510,gotVoice,&seen) && s.used);
    assert(pkFeed(&s,raw+510,6,gotVoice,&seen) && !s.used && !s.candidates);
    raw[2]=0; raw[3]=35; raw[12]=0xfc;
    memcpy(raw+13,"Bluetooth Profile Required",26);
    assert(!pkFeed(&s,raw,39,gotVoice,&seen) && s.profile);
    s=(PKStream){0}; raw[3]=8;
    assert(!pkFeed(&s,raw,13,gotVoice,&seen) && s.invalid);
    PKText t={0}; seen=0;
    memset(raw,' ',sizeof raw); raw[1023]='\n';
    assert(pkTextFeed(&t,raw,sizeof raw,1,gotVoice,&seen));
    for (unsigned i=0;i<4;i++) {
        pdu[9]=65534+i; pdu[10]=(uint16_t)(65534+i)>>8;
        n=addACL(raw,0,0x2002,pdu,107);
        if (i==2) raw[15]=65;
        char line[512]="Nov 14 22:13:20.000\tATT Receive\tRECV\t";
        size_t end=strlen(line);
        for (size_t j=13;j<n;j++) end+=snprintf(line+end,sizeof line-end,"%02X%c",raw[j],j==n-1?'\t':' ');
        line[end++]='\n';
        for (size_t j=0;j<end;j++) assert(pkTextFeed(&t,(uint8_t *)line+j,1,1+i*.02,gotVoice,&seen));
    }
    assert(seen==4 && t.stream.merged==1 && t.formatted==4);
    assert(t.received==4 && t.known==4 && t.oversize==1);
    assert(t.stream.notifications==4 && t.stream.voiceSize==4 && t.stream.voiceMarker==4);
    puts("PASS PKLG byte boundaries, 100 fragmentation offsets, interleaving, expiry, CLI merged length, profile stop.");
}

static void diagnosticTests(void) {
    MicCandidate c={0};
    MicNotification hit={0};
    uint8_t raw[13+11+100]={0};
    raw[3]=sizeof raw-4;
    raw[12]=3;
    uint8_t *acl=raw+13;
    acl[0]=2; acl[1]=0x20; acl[2]=107; acl[4]=103; acl[6]=4;
    acl[8]=0x1b; acl[9]=42;
    uint8_t *value=acl+11;
    value[4]=93; value[5]=0xb8;
    for (size_t i=0;i<sizeof raw;i++) assert(micNotify(raw,i,&hit)!=MicVoice);
    for (int i=0;i<4;i++) {
        value[2]=i;
        assert(micNotify(raw,sizeof raw,&hit)==MicVoice);
        assert(micLockStream(&c,&hit)==(i>=2));
    }
    assert(micNotify(acl,111,&hit)==MicVoice);
    acl[9]=3;
    assert(micNotify(acl,111,&hit)==MicVoice && !micLockStream(&c,&hit));
    acl[1]=0x10;
    assert(micNotify(acl,111,&hit)!=MicVoice);
    acl[1]=0x20;
    acl[8]=0x12;
    assert(micNotify(acl,111,&hit)!=MicVoice);
    acl[8]=0x1b;
    value[99]=1;
    assert(micNotify(acl,111,&hit)!=MicVoice);
    const uint8_t profile[]="Bluetooth Profile Required";
    assert(micNotify(profile,sizeof profile,&hit)==MicProfile);
    uint8_t note[13+sizeof profile]={0};
    note[3]=sizeof note-4; note[12]=0xfc;
    memcpy(note+13,profile,sizeof profile);
    assert(micNotify(note,sizeof note,&hit)==MicProfile);
    puts("PASS profile stop, ATT bounds, padding, stream lock, source isolation.");
}

int main(void) {
    sideQualityTest();
    splitTextTest();
    packetTests();
    diagnosticTests();
    MicPacket p={0};
    uint8_t frame[micBytes]={0xff,1,0,0x23,0x01,99,0xb8};
    for (unsigned n=0;n<105;n++) assert(!micParse(frame,n,&p));
    assert(micParse(frame,105,&p) && p.length==99 && p.seq==0x123 && p.bytes==frame+6);
    assert(micParse(frame+1,104,&p) && p.seq==0x123);
    assert(micParse(frame,sizeof frame,&p));
    frame[5]=0xff;
    assert(!micParse(frame,sizeof frame,&p));
    frame[5]=99; frame[6]=0;
    assert(!micParse(frame,sizeof frame,&p));
    MicMetrics counter={0};
    assert(micSequence(&counter,65535,1));
    assert(micSequence(&counter,0,1.02));
    assert(!micSequence(&counter,0,1.03));
    assert(micSequence(&counter,2,1.06));
    assert(!micSequence(&counter,1,1.07));
    assert(counter.duplicates==1 && counter.missing==1 && counter.backwards==1);
    AudioConverterRef encoder=NULL,decoder=NULL;
    OSStatus e=micConverter(&encoder,true),d=micConverter(&decoder,false);
    printf("Opus encoder=%d decoder=%d\n",(int)e,(int)d);
    if (e || d) return 1;
    AudioConverterRef floating=NULL;
    assert(sideConverter(&floating)==noErr);
    double floatEnergy=0;
    packetDecodeTest();
    UInt32 bitrate=64000;
    AudioConverterSetProperty(encoder,kAudioConverterEncodeBitRate,sizeof bitrate,&bitrate);
    int16_t tone[320],pcm[micSamples];
    MicMetrics stats={0};
    unsigned countB8=0,framed=0;
    double sine=0,cosine=0;
    for (int i=0;i<320;i++) tone[i]=(int16_t)(9000*sin(2*acos(-1.)*i*650/16000));
    for (int i=0;i<250;i++) {
        uint8_t bytes[2048];
        MicInput in={tone,320,sizeof tone,{0}};
        AudioBufferList list={1,{{1,sizeof bytes,bytes}}};
        AudioStreamPacketDescription desc={0};
        UInt32 n=1;
        OSStatus err=AudioConverterFillComplexBuffer(encoder,micSupply,&in,&n,&list,&desc);
        if (err || n!=1) { printf("encode failed err=%d n=%u\n",(int)err,(unsigned)n); return 2; }
        p=(MicPacket){bytes,(unsigned)desc.mDataByteSize,(uint16_t)i};
        if (!i) printf("Synthetic TOC=%02x length=%u\n",bytes[0],p.length);
        if (bytes[0]==0xb8) countB8++;
        if (bytes[0]==0xb8 && p.length<=micBytes-6) {
            frame[3]=i; frame[4]=0; frame[5]=p.length;
            memcpy(frame+6,bytes,p.length);
            assert(micParse(frame,p.length+6,&p) && p.seq==i);
            framed++;
        }
        unsigned produced;
        err=micDecode(decoder,p,pcm,!i,&produced);
        if (err) { printf("decode failed err=%d\n",(int)err); return 3; }
        float wave[micSamples];
        unsigned samples=0;
        assert(!sideDecode(floating,p,wave,!i,&samples) && samples==produced);
        for (unsigned k=0;k<samples;k++) floatEnergy+=wave[k]*wave[k];
        for (unsigned j=0;j<produced;j++) {
            double phase=2*acos(-1.)*(stats.samples+j)*650/micRate;
            sine+=pcm[j]*sin(phase);
            cosine+=pcm[j]*cos(phase);
        }
        micLevel(&stats,pcm,produced);
    }
    double amplitude=2*hypot(sine,cosine)/stats.samples;
    printf("Round-trip %u packets / %u samples, B8=%u framed=%u, RMS %.1f dBFS, 650 Hz amplitude %.0f\n",
           stats.good,stats.samples,countB8,framed,10*log10(stats.power/stats.samples),amplitude);
    assert(stats.good==250 && framed>200 && amplitude>4000 && amplitude<14000 && !stats.clipped);
    assert(fabs(floatEnergy/stats.power-1)<.005);
    AudioConverterDispose(floating);
    AudioConverterDispose(encoder);
    AudioConverterDispose(decoder);
    puts("PASS framing, sequence, 48 kHz mono Opus and PCM.");
}
