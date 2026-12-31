// A private drag pasteboard type, never the general pasteboard. The only
// payload is a random per-run marker shared by the two test applications.
#ifndef A2540_DROP_H
#define A2540_DROP_H
#import <Cocoa/Cocoa.h>

static NSPasteboardType const dropType = @"local.vremoter.a2540-test.tile";
static const NSRect dropFrame = {{346,143},{270,218}};
static const NSRect crossTile = {{194,216},{138,72}};
static const NSRect crossLane = {{164,143},{452,218}};

static inline BOOL acceptsTile(id source, NSString *value, NSString *expected) {
    return !source && expected.length && [value isEqualToString:expected];
}

static inline BOOL crossPathAllowed(NSPoint current, NSPoint next, BOOL begin, BOOL own) {
    if (begin && (!own || !NSPointInRect(current,crossTile))) return NO;
    return NSPointInRect(current,crossLane) && NSPointInRect(next,crossLane);
}
#endif
