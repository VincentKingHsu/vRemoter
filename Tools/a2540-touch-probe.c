// Standalone macOS diagnostic. Run from the repository root:
//   dir=$(mktemp -d)
//   xcrun clang -std=c11 -Wall -Wextra Tools/a2540-touch-probe.c -framework CoreFoundation -framework IOKit -o "$dir/probe"
//   "$dir/probe" --check
//   "$dir/probe" --seconds 90
//   "$dir/probe" --gestures --seconds 180
// In gesture mode lift between trials. Compare high/medium/low on each
// stroke. Swipe thresholds are fractions of pad width, arcs are in degrees.
// Slide one finger without clicking. Output goes to stdout only. Ctrl-C stops.
// Exit: 0 matched (--check) or received coordinates, 1 API error, 2 no unique
// match, 3 no usable coordinates, 64 invalid arguments.

#include "a2540-device.h"
#include <math.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "a2540-gestures.h"

static volatile sig_atomic_t interrupted;
static void interrupt(int signalNumber) {
    (void)signalNumber;
    interrupted = 1;
}

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

// MultitouchSupport may call back on a background thread.
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static struct {
    Device target;
    unsigned frames, samples, strokes, skipped, invalid;
    unsigned points;
    float firstX, firstY, lastX, lastY, minX, maxX, minY, maxY;
    double lastPrint, armedAt, firstTime, lastTime;
    int32_t activePath;
    bool gestures;
    Stroke stroke;
    unsigned recognized[profileCount];
} probe;

static void reportGesture(void) {
    const Stroke *s = &probe.stroke;
    // Report the full contact interval even when recognition was cancelled
    // early. Geometry and the analyzed count freeze at cancellation.
    printf("#%u %.0fms end=(%.2f,%.2f) analyzed=%u/%u dx=%+.3f dy=%+.3f path=%.3f "
           "rim=%.0f%% arc=%+.0f° abs=%.0f°",
           probe.strokes, 1000 * (probe.lastTime - probe.firstTime), probe.lastX, probe.lastY,
           s->samples, probe.points, s->x - s->x0, s->y - s->y0, s->travel,
           s->travel ? 100 * s->rimTravel / s->travel : 0, s->angle, s->absoluteAngle);
    for (int i = 0; i < profileCount; i++) {
        Decision d = decide(s, profiles[i]);
        if (d.gesture != Ignore) probe.recognized[i]++;
        printf(" %s", d.gesture == Ignore ? d.reason : gestureNames[d.gesture]);
    }
    putchar('\n');
}

static void finishStroke(void) {
    if (probe.points) {
        if (probe.gestures) {
            reportGesture();
        } else {
            printf("stroke %u: %u points  (%.3f,%.3f) -> (%.3f,%.3f)  x=[%.3f,%.3f] y=[%.3f,%.3f]\n",
                   probe.strokes, probe.points, probe.firstX, probe.firstY, probe.lastX, probe.lastY,
                   probe.minX, probe.maxX, probe.minY, probe.maxY);
        }
    }
    probe.stroke = (Stroke){0};
    probe.points = 0;
}

static void receiveFrame(Device device, const void *data, size_t count, double timestamp,
                         size_t frame, void *context) {
    (void)frame;
    (void)context;
    pthread_mutex_lock(&lock);
    if (!device || device != probe.target) goto done;
    probe.frames++;
    if (count != 1 || !data) {
        if (count) probe.skipped++;
        if (count && probe.gestures) probe.stroke.cancelled = "ambiguous-contact";
        else finishStroke();
        goto done;
    }
    ContactPrefix contact;
    memcpy(&contact, data, sizeof(contact));
    if (contact.state != 3 && contact.state != 4) { // finger down or touching
        if (probe.gestures && contact.state != 0 && contact.state != 5 &&
            contact.state != 6 && contact.state != 7) {
            if (probe.points) probe.stroke.cancelled = "lost-contact";
        } else {
            finishStroke();
        }
        goto done;
    }
    float x = contact.x, y = contact.y;
    if (!isfinite(x) || !isfinite(y) || x < 0 || x > 1 || y < 0 || y > 1) {
        probe.invalid++;
        if (probe.gestures) probe.stroke.cancelled = "invalid";
        goto done;
    }
    if (!probe.points) {
        probe.strokes++;
        if (probe.gestures) {
            probe.firstTime = timestamp;
            probe.activePath = contact.path;
            printf("+%.2fs #%u start=(%.2f,%.2f)\n", now() - probe.armedAt, probe.strokes, x, y);
        }
        probe.firstX = probe.minX = probe.maxX = x;
        probe.firstY = probe.minY = probe.maxY = y;
    }
    probe.lastX = x;
    probe.lastY = y;
    probe.minX = fminf(probe.minX, x);
    probe.maxX = fmaxf(probe.maxX, x);
    probe.minY = fminf(probe.minY, y);
    probe.maxY = fmaxf(probe.maxY, y);
    probe.samples++;
    probe.points++;
    if (probe.gestures) {
        probe.lastTime = timestamp;
        if (probe.activePath != contact.path && !probe.stroke.cancelled)
            probe.stroke.cancelled = "changed-contact";
        addPoint(&probe.stroke, x, y, timestamp);
        goto done;
    }
    double t = now();
    if (probe.points == 1 || t - probe.lastPrint >= 0.08) {
        printf("  %u  x=%.3f y=%.3f\n", probe.strokes, x, y);
        probe.lastPrint = t;
    }
done:
    pthread_mutex_unlock(&lock);
}

static int listenToRemote(Device device, long seconds) {
    signal(SIGINT, interrupt);
    signal(SIGTERM, interrupt);
    probe.target = device;
    probe.armedAt = now();
    MTRegisterContactFrameCallbackWithRefcon(device, receiveFrame, NULL);
    int32_t status = MTDeviceStart(device, 0);
    if (status) {
        MTUnregisterContactFrameCallback(device, receiveFrame);
        fprintf(stderr, "MTDeviceStart failed: 0x%08x\n", (unsigned)status);
        return 1;
    }
    if (probe.gestures) {
        printf("Lift to classify. High / medium / low (swipe, arc):");
        for (int i = 0; i < profileCount; i++)
            printf(" (%.2f, %.0f°)", profiles[i].swipe, profiles[i].arcDegrees);
        puts("\nOnly left/right/up/down/cw/ccw count. All other labels are rejections.");
    }
    printf("Ready for A2540 single-finger %s (%ld s, Ctrl-C to stop).\n",
           probe.gestures ? "gestures" : "coordinates", seconds);
    double end = now() + seconds;
    while (!interrupted && now() < end) {
        if (CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false) == kCFRunLoopRunFinished)
            nanosleep(&(struct timespec){.tv_nsec = 100000000}, NULL);
    }
    MTUnregisterContactFrameCallback(device, receiveFrame);
    status = MTDeviceStop(device);
    pthread_mutex_lock(&lock);
    probe.target = NULL;
    if (probe.gestures) probe.stroke.cancelled = "interrupted";
    finishStroke();
    if (probe.gestures)
        printf("Recognized high/medium/low: %u/%u/%u\n",
               probe.recognized[0], probe.recognized[1], probe.recognized[2]);
    printf("frames=%u coordinates=%u strokes=%u skipped=%u invalid=%u\n",
           probe.frames, probe.samples, probe.strokes, probe.skipped, probe.invalid);
    int result = probe.samples ? 0 : 3;
    pthread_mutex_unlock(&lock);
    if (status) {
        fprintf(stderr, "MTDeviceStop failed: 0x%08x\n", (unsigned)status);
        return 1;
    }
    return result;
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    bool check = argc == 2 && strcmp(argv[1], "--check") == 0;
    long seconds = 60;
    probe.gestures = argc >= 2 && strcmp(argv[1], "--gestures") == 0;
    int first = probe.gestures ? 2 : 1;
    if (argc == first + 2 && strcmp(argv[first], "--seconds") == 0) {
        char *end;
        seconds = strtol(argv[first + 1], &end, 10);
        if (*end || seconds < 1 || seconds > 600) seconds = 0;
    } else if (argc != first && !check) {
        seconds = 0;
    }
    if (!seconds) {
        fprintf(stderr, "Usage: %s --check | [--gestures] [--seconds 1..600]\n", argv[0]);
        return 64;
    }
    Device target;
    int result = copyRemoteTouch(&target);
    if (result) return result;
    if (!check) result = listenToRemote(target, seconds);
    CFRelease(target);
    return result;
}
