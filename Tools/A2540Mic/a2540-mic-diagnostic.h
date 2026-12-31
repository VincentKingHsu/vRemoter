// Optional one-shot system diagnostic. No daemon, elevated process,
// settings changes, authorization database edits, files or network.
#import <Security/Authorization.h>
#import <Security/AuthorizationTags.h>
#import <xpc/xpc.h>
#include "a2540-mic-frames.h"

typedef NS_ENUM(NSInteger, MicMessage) {
    MicReady, MicFrame, MicNeedsProfile, MicNotAllowed, MicNoResponse,
    MicUnavailable, MicLimit
};
typedef void (^MicNotice)(MicMessage, NSData *);

@interface MicDiagnostic : NSObject {
    xpc_connection_t channel;
    AuthorizationRef grant;
    MicCandidate source;
    BOOL used,ready,closed;
    double started;
    unsigned events,matched;
    size_t volume;
    MicNotice notice;
}
- (BOOL)authorize;
- (BOOL)connectOnce:(MicNotice)handler;
- (BOOL)canRecord;
- (void)shutdown;
@end

@implementation MicDiagnostic
- (void)forgetGrant {
    if (!grant) return;
    AuthorizationFree(grant,kAuthorizationFlagDestroyRights);
    grant=NULL;
}
- (void)shutdown {
    @synchronized(self) {
        if (closed) return;
        closed=YES;
        if (channel) xpc_connection_cancel(channel);
        channel=nil;
        [self forgetGrant];
        memset(&source,0,sizeof source);
        notice=nil;
        printf("Diagnostic closed. Ready=%d VoiceCandidates=%u\n",ready,matched);
    }
}
- (void)emit:(MicMessage)code data:(NSData *)data {
    MicNotice callback=notice;
    if (callback) dispatch_async(dispatch_get_main_queue(),^{ callback(code,data); });
}
- (void)endWith:(MicMessage)code {
    printf("Diagnostic service ended: code=%ld beforeReady=%d\n",(long)code,!ready);
    [self emit:code data:nil];
    [self shutdown];
}
- (BOOL)canRecord {
    @synchronized(self) { return ready && !closed; }
}
- (void)accepted {
    if (ready) return;
    ready=YES;
    [self forgetGrant];
    [self emit:MicReady data:nil];
}
- (void)message:(xpc_object_t)message {
    @synchronized(self) {
        if (closed) return;
        if (uptime()-started>=10. || ++events>24000) { [self endWith:MicLimit]; return; }
        if (xpc_get_type(message)!=XPC_TYPE_DICTIONARY) { [self endWith:MicUnavailable]; return; }
        xpc_object_t auth=xpc_dictionary_get_value(message,"RequiresAuth");
        if (auth) {
            if (xpc_get_type(auth)!=XPC_TYPE_BOOL || xpc_bool_get_value(auth))
                [self endWith:MicNotAllowed];
            else [self accepted];
            return;
        }
        size_t n=0;
        const uint8_t *bytes=xpc_dictionary_get_data(message,"packet",&n);
        if (!bytes || !n) return;
        if (n>65552 || (volume+=n)>8*1024*1024) { [self endWith:MicLimit]; return; }
        MicNotification frame;
        MicDisposition status=micNotify(bytes,n,&frame);
        if (status==MicProfile) { [self endWith:MicNeedsProfile]; return; }
        if (status==MicSkip) return;
        [self accepted];
        if (status!=MicVoice) return;
        if (++matched>600) { [self endWith:MicLimit]; return; }
        BOOL locked=source.count==3;
        if (!micLockStream(&source,&frame)) return;
        if (!locked) {
            for (unsigned i=0;i<2;i++)
                [self emit:MicFrame data:[NSData dataWithBytes:source.frames[i] length:source.lengths[i]]];
            memset(source.frames,0,sizeof source.frames);
        }
        [self emit:MicFrame data:[NSData dataWithBytes:frame.value length:frame.length]];
    }
}
- (BOOL)authorize {
    if (used || closed) return NO;
    used=YES;
    // Explicit user authentication in macOS UI. The tool does not see
    // credentials. Never create or alter an authorization right.
    char purpose[]="A2540 麦克风一次性蓝牙诊断（最多 10 秒，不保存蓝牙流量）";
    AuthorizationItem prompt={kAuthorizationEnvironmentPrompt,strlen(purpose),purpose,0};
    AuthorizationEnvironment environment={1,&prompt};
    AuthorizationItem item={"system.privilege.admin",0,NULL,0};
    AuthorizationRights rights={1,&item};
    OSStatus result=AuthorizationCreate(&rights,&environment,
        kAuthorizationFlagInteractionAllowed|kAuthorizationFlagExtendRights,&grant);
    if (result || !grant || quitting) {
        printf("System authorization not obtained (%d).\n",(int)result);
        [self shutdown];
        return NO;
    }
    puts("Authorization granted. No diagnostic connection yet.");
    return YES;
}
- (BOOL)connectOnce:(MicNotice)handler {
    if (!used || closed || !grant || !handler || channel) return NO;
    AuthorizationExternalForm form={0};
    if (AuthorizationMakeExternalForm(grant,&form)!=errAuthorizationSuccess) {
        memset_s(&form,sizeof form,0,sizeof form);
        [self shutdown]; return NO;
    }
    notice=[handler copy];
    dispatch_queue_t queue=dispatch_queue_create("local.A2540.MicDiag",DISPATCH_QUEUE_SERIAL);
    channel=xpc_connection_create_mach_service("com.apple.bluetooth.BTPacketLogger",
        queue,XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
    if (!channel) {
        memset_s(&form,sizeof form,0,sizeof form);
        [self shutdown]; return NO;
    }
    xpc_object_t request=xpc_dictionary_create_empty();
    xpc_dictionary_set_data(request,"Authentication",&form,sizeof form);
    memset_s(&form,sizeof form,0,sizeof form);
    __weak MicDiagnostic *weak=self;
    void (^receive)(xpc_object_t)=^(xpc_object_t message) {
        @autoreleasepool { [weak message:message]; }
    };
    started=uptime();
    puts("One-shot diagnostic handshake started.");
    xpc_connection_t active=channel;
    xpc_connection_set_event_handler(active,receive);
    xpc_connection_activate(active);
    xpc_connection_send_message_with_reply(active,request,queue,receive);
    dispatch_queue_t guard=dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),guard,^{
        @synchronized(self) { if (!self->closed && !self->ready) [self endWith:MicNoResponse]; }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC),guard,^{
        @synchronized(self) { if (!self->closed) [self endWith:MicLimit]; }
    });
    return YES;
}
@end
