// Manual, one-response diagnostic. No Authorization Services, profiles,
// preference changes, packet reads, printing of XPC dictionaries or retries.
#include <xpc/xpc.h>
#include <dispatch/dispatch.h>
#include <stdio.h>
#include <string.h>

int main(int argc,char **argv) {
    if (argc!=2 || strcmp(argv[1],"--check")) {
        fputs("Use --check to query only RequiresAuth.\n",stderr);
        return 2;
    }
    dispatch_queue_t queue=dispatch_queue_create("local.A2540.MicAccess",NULL);
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    // Match the system service only. This flag checks its identity, it
    // does not grant the caller elevated privileges.
    xpc_connection_t c=xpc_connection_create_mach_service("com.apple.bluetooth.BTPacketLogger",
        queue,XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
    if (!c) return 1;
    __block int result=-1;
    void (^check)(xpc_object_t)=^(xpc_object_t response) {
        if (result!=-1) return;
        xpc_connection_cancel(c);
        result=2;
        if (xpc_get_type(response)==XPC_TYPE_DICTIONARY) {
            xpc_object_t value=xpc_dictionary_get_value(response,"RequiresAuth");
            if (value && xpc_get_type(value)==XPC_TYPE_BOOL) result=xpc_bool_get_value(value) ? 1 : 0;
        } else if (xpc_get_type(response)==XPC_TYPE_ERROR) result=3;
        dispatch_semaphore_signal(done);
    };
    xpc_connection_set_event_handler(c,check);
    xpc_connection_activate(c);
    xpc_object_t request=xpc_dictionary_create_empty();
    xpc_connection_send_message_with_reply(c,request,queue,check);
    if (dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC))) {
        xpc_connection_cancel(c);
        puts("No response in 2s. Closed.");
        return 1;
    }
    const char *status[]={"RequiresAuth=false","RequiresAuth=true","No authorization flag","XPC error"};
    printf("%s. Closed.\n",status[result]);
    return result<2 ? 0 : 1;
}
