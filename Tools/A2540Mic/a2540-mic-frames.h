// Bounded filter for one optional local diagnostic. Pass only inbound
// ATT notifications matching remote voice framing. No packet dump or
// storage of arbitrary traffic. Frame pointers are valid for this call only.
typedef struct {
    uint16_t handle, attribute;
    const uint8_t *value;
    size_t length;
    MicPacket packet;
} MicNotification;

typedef enum { MicSkip, MicTraffic, MicVoice, MicProfile } MicDisposition;

static uint16_t micLE16(const uint8_t *p) { return (uint16_t)(p[0]|p[1]<<8); }
static bool micProfile(const uint8_t *p,size_t n) {
    const char note[]="Bluetooth Profile Required";
    return (n==sizeof note-1 || (n==sizeof note && p[n-1]==0)) &&
        !memcmp(p,note,sizeof note-1);
}

static MicDisposition micNotify(const uint8_t *p, size_t n, MicNotification *hit) {
    if (!p || !n || !hit || n>65552) return MicSkip;
    bool inbound=false;
    if (micProfile(p,n)) return MicProfile;
    if (n>=13 && (((uint32_t)p[0]<<24)|((uint32_t)p[1]<<16)|(p[2]<<8)|p[3])==n-4) {
        if (p[12]==0xfc && micProfile(p+13,n-13)) return MicProfile;
        if (p[12]!=3) return MicTraffic;
        p+=13; n-=13; inbound=true;
    } else if (n>=5 && (p[0]==3 || p[0]==2) && micLE16(p+3)==n-5) {
        p++; n--; inbound=true;
    } else if (n>=13 && p[8]==3 && micLE16(p+11)==n-13) {
        p+=9; n-=9; inbound=true;
    }
    if (n<11 || micLE16(p+2)!=n-4) return inbound ? MicTraffic : MicSkip;
    uint16_t flags=micLE16(p);
    if ((flags&0xc000) || (flags&0x3000)==0x1000 || micLE16(p+4)!=n-8 ||
        micLE16(p+6)!=4 || (p[8]!=0x1b && p[8]!=0x1d))
        return inbound ? MicTraffic : MicSkip;
    size_t size=n-11;
    uint16_t attr=micLE16(p+9);
    MicPacket packet;
    if (!attr || size<90 || size>110 || !micParse(p+11,size,&packet) ||
        packet.length<65 || packet.length>103) return MicTraffic;
    *hit=(MicNotification){flags&0xfff,attr,p+11,size,packet};
    return MicVoice;
}

// Keep at most two *validated voice* candidates. Reject interleaved
// sources once a single handle/attribute pair is locked.
typedef struct {
    unsigned count;
    uint16_t handle,attribute,last;
    uint8_t frames[2][110];
    unsigned lengths[2];
} MicCandidate;

static bool micLockStream(MicCandidate *c,const MicNotification *p) {
    bool same=c->handle==p->handle && c->attribute==p->attribute;
    if (c->count==3) return same;
    if (!same || (uint16_t)(p->packet.seq-c->last)!=1) {
        *c=(MicCandidate){.handle=p->handle,.attribute=p->attribute};
    }
    c->last=p->packet.seq;
    if (c->count<2) {
        c->lengths[c->count]=(unsigned)p->length;
        memcpy(c->frames[c->count],p->value,p->length);
    }
    return ++c->count==3;
}
