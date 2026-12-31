// Incremental Apple PacketLogger stream. Include after a2540-mic-frames.h.
// The caller retains no packet file. Skip unrelated records by length and
// keep partial PDUs only for short inbound ATT notifications/indications.
#ifndef A2540_MIC_PKLG_H
#define A2540_MIC_PKLG_H
typedef void (*PKVoice)(void *,const uint8_t *,size_t,double);

typedef struct {
    double time;
    uint16_t handle,expected,have;
    uint8_t pdu[117]; // L2CAP header + ATT op and attribute + 110 bytes
} PKPart;

typedef struct {
    uint8_t prefix[13],body[121];
    size_t used,left,kept;
    unsigned records,incoming,fragments,reassembled,merged,unmatched,broken,candidates,accepted;
    unsigned expired,replaced,overshot;
    unsigned notifications,voiceSize,voiceMarker;
    // Length counts only. Never preserve other notification payloads.
    unsigned shortValue,midValue,longValue,otherSplit,continuations;
    bool profile,invalid;
    double time,firstTime,prior[2];
    PKPart parts[4];
    MicCandidate source;
} PKStream;

static uint32_t pkBE32(const uint8_t *p) {
    return ((uint32_t)p[0]<<24)|((uint32_t)p[1]<<16)|((uint32_t)p[2]<<8)|p[3];
}

static void pkComplete(PKStream *s,uint16_t handle,const uint8_t *p,size_t n,
                       PKVoice emit,void *ctx) {
    if (n<97 || n>117 || micLE16(p)!=n-4 || micLE16(p+2)!=4 ||
        (p[4]!=0x1b && p[4]!=0x1d) || !micLE16(p+5)) return;
    MicNotification hit={.handle=handle,.attribute=micLE16(p+5),.value=p+7,.length=n-7};
    s->voiceSize++;
    if (hit.value[5]==0xb8) s->voiceMarker++;
    if (!micParse(hit.value,hit.length,&hit.packet) ||
        hit.packet.length<65 || hit.packet.length>103) return;
    s->candidates++;
    bool locked=s->source.count==3;
    if (!micLockStream(&s->source,&hit)) {
        if (!locked) s->prior[s->source.count-1]=s->time;
        return;
    }
    if (!locked) {
        for (unsigned i=0;i<2;i++) {
            emit(ctx,s->source.frames[i],s->source.lengths[i],s->prior[i]);
            s->accepted++;
        }
        memset(s->source.frames,0,sizeof s->source.frames);
    }
    emit(ctx,hit.value,hit.length,s->time);
    s->accepted++;
}

static void pkACL(PKStream *s,const uint8_t *p,size_t n,PKVoice emit,void *ctx) {
    if (n<5 || micLE16(p+2)!=n-4) { s->broken++; return; }
    uint16_t flags=micLE16(p),handle=flags&0xfff;
    if ((flags&0xc000) || handle>0xeff) return;
    const uint8_t *data=p+4;
    unsigned size=(unsigned)n-4;
    PKPart *slot=NULL,*empty=NULL;
    for (unsigned i=0;i<4;i++) {
        PKPart *part=s->parts+i;
        if (part->have && (s->time<part->time || s->time-part->time>.25)) {
            *part=(PKPart){0};
            s->expired++; s->broken++;
        }
        if (!part->have) empty=part;
        else if (part->handle==handle) slot=part;
    }
    if ((flags&0x3000)==0x1000) {
        s->continuations++;
        if (!slot) { s->unmatched++; return; }
        if (size>(unsigned)(slot->expected-slot->have)) {
            *slot=(PKPart){0}; s->overshot++; s->broken++; return;
        }
        memcpy(slot->pdu+slot->have,data,size);
        slot->have+=size;
        if (slot->have==slot->expected) {
            s->reassembled++;
            pkComplete(s,handle,slot->pdu,slot->have,emit,ctx);
            *slot=(PKPart){0};
        }
        return;
    }
    if (slot) { *slot=(PKPart){0}; empty=slot; s->replaced++; s->broken++; }
    if (size<7 || micLE16(data+2)!=4 || (data[4]!=0x1b && data[4]!=0x1d)) return;
    s->notifications++;
    unsigned want=4u+micLE16(data);
    if (want<97 || want>117) {
        if (want<7) { s->broken++; return; }
        if (want<=39) s->shortValue++;
        else if (want<97) s->midValue++;
        else s->longValue++;
        if (size<want) s->otherSplit++;
        return;
    }
    if (size==want) { pkComplete(s,handle,data,size,emit,ctx); return; }
    if (size>want || !empty || (flags&0x3000)==0x3000) { s->broken++; return; }
    s->fragments++;
    *empty=(PKPart){.time=s->time,.handle=handle,.expected=want,.have=size};
    memcpy(empty->pdu,data,size);
}

// A read may end anywhere, including in the 4-byte big-endian size.
// A damaged size terminates parsing. Never scan arbitrary data for magic.
static inline bool pkFeed(PKStream *s,const uint8_t *p,size_t n,PKVoice emit,void *ctx) {
    if (!s || (!p && n) || !emit || s->profile || s->invalid) return false;
    while (n) {
        if (s->used<13) {
            size_t take=n<13-s->used ? n : 13-s->used;
            memcpy(s->prefix+s->used,p,take);
            p+=take; n-=take; s->used+=take;
            if (s->used!=13) return true;
            uint32_t size=pkBE32(s->prefix);
            if (size<9 || size>65548 || s->records>=150000) {
                s->invalid=true; return false;
            }
            s->left=size-9;
            s->time=pkBE32(s->prefix+4)+pkBE32(s->prefix+8)*1.e-6;
            if (!s->records) s->firstTime=s->time;
            s->kept=0;
        }
        size_t take=n<s->left ? n : s->left;
        uint8_t type=s->prefix[12];
        if ((type==3 || type==0xfc) && s->left+s->kept<=sizeof s->body) {
            memcpy(s->body+s->kept,p,take);
            s->kept+=take;
        } else if (s->left>sizeof s->body) {
            // A large, skipped record can span many reads. Remember to
            // discard its tail even when the final read is short.
            s->prefix[12]=0xff;
        }
        p+=take; n-=take; s->left-=take;
        if (s->left) return true;
        s->records++;
        if (type==0xfc && micProfile(s->body,s->kept)) s->profile=true;
        if (type==3 && s->kept) {
            s->incoming++;
            pkACL(s,s->body,s->kept,emit,ctx);
        }
        memset(s->body,0,sizeof s->body);
        s->used=0;
        if (s->profile) return false;
    }
    return true;
}

// packetlogger convert -s -f tpdr, verified with Apple's 26.0 binary.
// Never log a line. Reject a long line in its entirety, including its tail.
typedef struct {
    PKStream stream;
    char row[512];
    size_t used;
    bool skip;
    unsigned lines,formatted,traffic,received,known,l2cap,oversize,otherSize,otherMedium,tooLong;
    bool denied;
} PKText;

static int pkDigit(char c) {
    if (c>='0' && c<='9') return c-'0';
    if (c>='A' && c<='F') return c-'A'+10;
    if (c>='a' && c<='f') return c-'a'+10;
    return -1;
}

static void pkRow(PKText *t,double now,PKVoice emit,void *ctx) {
    PKStream *s=&t->stream;
    if (strstr(t->row,"Bluetooth Profile Required")) { s->profile=true; return; }
    if (!strchr(t->row,'\t') && (strstr(t->row,"privilege") || strstr(t->row,"not permitted") ||
        strstr(t->row,"Permission denied") || strstr(t->row,"Unauthorized"))) {
        t->denied=true; return;
    }
    char *field=t->row,*cols[4]={0};
    for (int i=0;i<4;i++) {
        if (!field) return;
        cols[i]=field;
        field=strchr(field,'\t');
        if (field) *field++=0;
    }
    if (strcmp(cols[2],"RECV") && strcmp(cols[2],"SEND")) return;
    t->formatted++;
    bool note=!strcmp(cols[1],"Note"),att=!strcmp(cols[1],"ATT Receive");
    if (!note && *cols[0] && *cols[1] && *cols[3]) t->traffic++;
    if (!note && !strcmp(cols[2],"RECV")) t->received++;
    // When the first segment arrives alone, Apple's CLI labels it L2CAP
    // Receive. The continuation is ACL Receive. The complete offline
    // conversion of the same pair can be a single ATT Receive row.
    bool l2cap=!strcmp(cols[1],"L2CAP Receive");
    if (!note && strcmp(cols[2],"RECV")) return;
    if (!note && !l2cap && !att && strcmp(cols[1],"ACL Receive")) {
        // Unrecognized rows: account for column length without decoding.
        size_t chars=strlen(cols[3]);
        if (chars>=302 && chars<=363) t->otherSize++;
        else if (chars>=92 && chars<302) t->otherMedium++;
        return;
    }
    if (l2cap) t->l2cap++;
    else if (!note) t->known++;
    uint8_t bytes[121]={0};
    size_t n=0;
    const char *p=cols[3];
    while (*p) {
        if (n==sizeof bytes) { if (!note) t->tooLong++; return; }
        if (!p[1]) return;
        int high=pkDigit(*p++),low=pkDigit(*p++);
        if (high<0 || low<0) return;
        bytes[n++]=(uint8_t)(high*16+low);
        if (*p && *p++!=' ') return;
    }
    if (note) {
        if (micProfile(bytes,n)) s->profile=true;
        return;
    }
    // On a reassembled ATT row the CLI can retain the first fragment's
    // ACL length. Only normalize it if the complete L2CAP size agrees.
    if (att && n>=101 && (bytes[1]&0x30)!=0x10 && micLE16(bytes+2)>=7 &&
        micLE16(bytes+2)<n-4 && micLE16(bytes+4)==n-8 &&
        micLE16(bytes+6)==4 && (bytes[8]==0x1b || bytes[8]==0x1d)) {
        bytes[2]=(uint8_t)(n-4); bytes[3]=0;
        s->merged++;
    }
    if (!s->records++) s->firstTime=now;
    s->time=now;
    s->incoming++;
    pkACL(s,bytes,n,emit,ctx);
    memset(bytes,0,sizeof bytes);
}

static inline bool pkTextFeed(PKText *t,const uint8_t *p,size_t n,double now,PKVoice emit,void *ctx) {
    if (!t || (!p && n) || !emit || t->denied || t->stream.invalid || t->stream.profile) return false;
    for (size_t i=0;i<n;i++) {
        if (p[i]=='\n') {
            if (++t->lines>150000) t->stream.invalid=true;
            if (t->skip) t->oversize++;
            if (!t->skip && !t->stream.invalid) pkRow(t,now,emit,ctx);
            memset(t->row,0,sizeof t->row);
            t->used=0; t->skip=false;
            if (t->denied || t->stream.invalid || t->stream.profile) return false;
        } else if (!p[i] || t->used>=sizeof t->row-1) t->skip=true;
        else if (!t->skip && p[i]!='\r') t->row[t->used++]=(char)p[i];
    }
    return true;
}
#endif
