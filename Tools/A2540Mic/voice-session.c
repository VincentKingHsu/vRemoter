// One opt-in developer session. No shell, command-line parameters, file
// output, configuration or paths from the app. Both inherited pipes were
// opened and unlinked by the ordinary user before the password prompt.
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#ifndef SESSION_TEST
#include <Security/Security.h>
#define TOOL "/Volumes/Additional Tools/Hardware/PacketLogger.app/Contents/Resources/packetlogger"
#define SESSION_MS 28799000
#define PRESS_MS 64700
#define WATCH_MS 12000
#endif

static volatile sig_atomic_t stopping;
static void stopSignal(int sig) { (void)sig; stopping=1; }
static int64_t now(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC)/1000000; }
static int left(int64_t end) { int64_t d=end-now(); return d<=0 ? 0 : (int)d; }
static int64_t earlier(int64_t a,int64_t b) { return a<b ? a : b; }
static bool fifo(int fd, int mode) {
    struct stat s;
    return !fstat(fd,&s) && S_ISFIFO(s.st_mode) && (fcntl(fd,F_GETFL)&O_ACCMODE)==mode;
}
#ifndef SESSION_TEST
static bool appleTool(void) {
    char path[PATH_MAX];
    struct statfs mount;
    if (!realpath(TOOL,path) || strcmp(path,TOOL) || statfs(path,&mount) ||
        !(mount.f_flags&MNT_RDONLY) || strcmp(mount.f_mntonname,"/Volumes/Additional Tools")) return false;
    CFURLRef url=CFURLCreateFromFileSystemRepresentation(NULL,(const UInt8 *)TOOL,strlen(TOOL),false);
    SecStaticCodeRef code=NULL;
    SecRequirementRef requirement=NULL;
    bool ok=url && !SecStaticCodeCreateWithPath(url,kSecCSDefaultFlags,&code) &&
        !SecRequirementCreateWithString(CFSTR("anchor apple and identifier \"com.apple.packetlogger\""),
                                        kSecCSDefaultFlags,&requirement) &&
        !SecStaticCodeCheckValidity(code,kSecCSStrictValidate,requirement);
    if (requirement) CFRelease(requirement);
    if (code) CFRelease(code);
    if (url) CFRelease(url);
    return ok;
}
#endif

// The sole producer has a second hard deadline even if the supervisor dies.
// It cannot read the command pipe or write to the terminal.
static pid_t start(int *stream,int64_t deadline) {
    int fds[2];
    if (pipe(fds)) return -1;
    pid_t pid=-1;
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    if (posix_spawn_file_actions_init(&actions)) goto done;
    if (posix_spawnattr_init(&attr)) goto actionsDone;
    char duration[20];
    int budget=left(deadline)-250;
    if (budget<1000) goto attrDone;
    snprintf(duration,sizeof duration,"%d.%03d",budget/1000,budget%1000);
    char *args[]={"/usr/bin/timeout","-f","-s","INT","-k","0.15",duration,
                  TOOL,"convert","-s","-f","tpdr",NULL};
    char *env[]={"PATH=/usr/bin:/bin:/usr/sbin:/sbin","LANG=C","HOME=/var/empty",NULL};
    if (posix_spawnattr_setflags(&attr,POSIX_SPAWN_SETPGROUP|POSIX_SPAWN_CLOEXEC_DEFAULT) ||
        posix_spawnattr_setpgroup(&attr,0) ||
        posix_spawn_file_actions_addopen(&actions,0,"/dev/null",O_RDONLY,0) ||
        posix_spawn_file_actions_adddup2(&actions,fds[1],1) ||
        posix_spawn_file_actions_adddup2(&actions,fds[1],2) ||
        posix_spawn(&pid,args[0],&actions,&attr,args,env)) pid=-1;
attrDone:
    posix_spawnattr_destroy(&attr);
actionsDone:
    posix_spawn_file_actions_destroy(&actions);
done:
    close(fds[1]);
    if (pid>0) *stream=fds[0]; else close(fds[0]);
    return pid;
}
static void reap(pid_t pid,int fd) {
    close(fd);
    // Dedicated child group, never signal the app or the invoking terminal.
    kill(-pid,SIGINT);
    for (int i=0;i<15;++i) {
        siginfo_t info={0};
        if (!waitid(P_PID,pid,&info,WNOHANG|WEXITED|WNOWAIT) && info.si_pid==pid) break;
        usleep(10000);
    }
    kill(-pid,SIGKILL);
    while (waitpid(pid,NULL,0)<0 && errno==EINTR) {}
}

// Big-endian length, 0 = invitation, 0xffff = producer spawned (no payload).
// 1..4096 = opaque bytes. One pending
// frame maximum. A slow or closed reader cannot keep a diagnostic alive.
static bool sendFrame(uint8_t *frame,size_t length,int64_t limit) {
    frame[0]=length>>8; frame[1]=length;
    size_t n=length==UINT16_MAX ? 2 : length+2;
    limit=earlier(limit,now()+500);
    while (!stopping && left(limit)) {
        ssize_t count=write(1,frame,n);
        if (count>0) {
            n-=count;
            if (!n) return true;
            frame+=count;
        } else if (count<0 && (errno==EAGAIN || errno==EINTR)) {
            struct pollfd out={1,POLLOUT,0};
            // Darwin FIFOs can lose a writable wakeup while the reader
            // drains or exits. Retry the write, still under the hard bound.
            int ms=left(limit);
            if (poll(&out,1,ms<20 ? ms : 20)<0 && errno!=EINTR) break;
        } else break;
    }
    return false;
}

static int session(void) {
    const int64_t end=now()+SESSION_MS;
    int64_t watch=now()+WATCH_MS, press=end;
    int stream=-1;
    pid_t child=-1;
    int result=1;
    uint8_t frame[4098]={0};
    if (!sendFrame(frame,0,end)) return 1;
    while (!stopping) {
        int64_t deadline=earlier(press,watch);
        struct pollfd p[2]={{0,POLLIN,0},{stream,POLLIN,0}};
        int timeout=left(deadline);
        if (!timeout) break;
        int rc=poll(p,child>0 ? 2 : 1,timeout);
        if (rc<0 && errno==EINTR) continue;
        if (rc<=0 || stopping || !left(deadline)) break;
        if (p[0].revents) {
            uint8_t command=0;
            if ((p[0].revents&POLLHUP) || read(0,&command,1)!=1) { result=0; break; }
            if (command=='Q') { result=0; break; }
            if (command=='H') { watch=now()+WATCH_MS; continue; }
            if (command=='S' && child>0) {
                reap(child,stream);
                child=-1; stream=-1; press=end;
                if (left(end)<5500 || !sendFrame(frame,0,end)) break;
                continue;
            }
            if (command!='G' || child>0 || left(end)<5500) break;
            press=earlier(now()+PRESS_MS,end);
            if (!appleTool() || stopping || !left(watch)) break;
            // A release or cancellation during signature checking wins.
            if (poll(p,1,0)>0) {
                if (p[0].revents&POLLHUP || read(0,&command,1)!=1 || command=='Q') { result=0; break; }
                if (command=='S') {
                    press=end;
                    if (!sendFrame(frame,0,end)) break;
                    continue;
                }
                if (command!='H') break;
                watch=now()+WATCH_MS;
            }
            child=start(&stream,press);
            if (child<=0) break;
            // This acknowledges the signed, time-bounded launch only.
            // It does not imply any BLE traffic or usable microphone data.
            if (!sendFrame(frame,UINT16_MAX,earlier(press,watch))) break;
        } else if (child>0 && p[1].revents) {
            ssize_t n=read(stream,frame+2,sizeof frame-2);
            if (n<=0) break;
            if (!sendFrame(frame,(size_t)n,deadline)) {
                if (errno==EPIPE) result=0; // App closed while we were writing.
                break;
            }
            memset_s(frame,sizeof frame,0,sizeof frame);
        }
    }
    if (child>0) reap(child,stream);
    memset_s(frame,sizeof frame,0,sizeof frame);
    return result;
}

int main(int argc,char **argv) {
    (void)argv;
#ifdef SESSION_TEST
    if (geteuid()==0) return 2;
#else
    if (geteuid()!=0 || getuid()!=0 || chdir("/") || !appleTool()) return 2;
#endif
    if (argc!=1 || !fifo(0,O_RDONLY) || !fifo(1,O_WRONLY)) return 2;
    struct rlimit zero={0,0};
    if (setrlimit(RLIMIT_CORE,&zero) || fcntl(1,F_SETFL,O_NONBLOCK)) return 2;
    signal(SIGPIPE,SIG_IGN);
    signal(SIGTERM,stopSignal); signal(SIGINT,stopSignal); signal(SIGHUP,stopSignal);
    return session();
}
