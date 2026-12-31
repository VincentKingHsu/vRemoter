// Isolated AppKit drag destination. No device access or event injection.
#import "a2540-drop.h"
#include <unistd.h>

@interface DropView : NSView {
    BOOL hovering;
    unsigned accepted;
}
@property(copy) NSString *marker;
@end

@implementation DropView
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSColor *accent = hovering || accepted ? NSColor.systemMintColor : NSColor.systemBlueColor;
    [accent setFill];
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:14 yRadius:14] fill];
    [[NSColor colorWithSRGBRed:.075 green:.16 blue:.23 alpha:1] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds,2,2) xRadius:12 yRadius:12] fill];
    NSString *title = hovering ? @"抬指放下" : accepted ?
        [NSString stringWithFormat:@"已收到  %u  次",accepted] : @"拖到这里";
    NSArray *lines = @[@"A2540-Drop",title,@"独立应用  ·  仅接收测试色块"];
    for (int i=0; i<3; i++) {
        NSDictionary *attrs = @{
            NSFontAttributeName:[NSFont systemFontOfSize:i==1?23:13 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName:i==1 ? NSColor.whiteColor : accent
        };
        CGFloat width = [lines[i] sizeWithAttributes:attrs].width;
        [lines[i] drawAtPoint:NSMakePoint((NSWidth(self.bounds)-width)/2,148-48*i)
               withAttributes:attrs];
    }
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    hovering = !sender.draggingSource && (sender.draggingSourceOperationMask & NSDragOperationCopy)
            && [sender.draggingPasteboard availableTypeFromArray:@[dropType]] != nil;
    self.needsDisplay = YES;
    if (hovering) puts("Receiver: external drag entered.");
    return hovering ? NSDragOperationCopy : NSDragOperationNone;
}
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    (void)sender;
    return hovering ? NSDragOperationCopy : NSDragOperationNone;
}
- (void)draggingExited:(id<NSDraggingInfo>)sender {
    (void)sender;
    hovering = NO;
    self.needsDisplay = YES;
}
- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)sender {
    return hovering && !sender.draggingSource;
}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    BOOL valid = hovering && acceptsTile(sender.draggingSource,
        [sender.draggingPasteboard stringForType:dropType],self.marker);
    hovering = NO;
    self.needsDisplay = YES;
    if (valid) printf("Receiver PID=%d: accepted native external drop #%u\n",getpid(),++accepted);
    return valid;
}
@end

int main(int argc,char **argv) {
    @autoreleasepool {
        setvbuf(stdout,NULL,_IOLBF,0);
        if (argc != 4) return 64;
        pid_t parent = getppid();
        NSString *marker = [NSString stringWithUTF8String:argv[1]];
        if (parent <= 1 || ![[NSUUID alloc] initWithUUIDString:marker]) return 64;
        [NSApplication sharedApplication];
        // An accessory process can activate briefly during finishLaunching,
        // which would (correctly) trip the source window's focus guard.
        // This drop-only panel never needs key status, a menu or Dock icon.
        if (![NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited]) return 1;
        NSRect rect = dropFrame;
        rect.origin = NSMakePoint(atof(argv[2]),atof(argv[3]));
        NSPanel *panel = [[NSPanel alloc] initWithContentRect:rect
            styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
            backing:NSBackingStoreBuffered defer:NO];
        panel.hidesOnDeactivate = NO;
        panel.level = NSFloatingWindowLevel;
        panel.opaque = NO;
        panel.backgroundColor = NSColor.clearColor;
        panel.hasShadow = NO;
        DropView *view = [[DropView alloc] initWithFrame:NSMakeRect(0,0,rect.size.width,rect.size.height)];
        view.marker = marker;
        [view registerForDraggedTypes:@[dropType]];
        panel.contentView = view;
        [panel orderFrontRegardless];
        printf("Receiver ready PID=%d parent=%d visible=%d key=%d\n",
               getpid(),parent,panel.visible,panel.keyWindow);
        double expiry = NSProcessInfo.processInfo.systemUptime+92;
        [NSTimer scheduledTimerWithTimeInterval:.25 repeats:YES block:^(NSTimer *timer){
            (void)timer;
            if (getppid()!=parent || NSProcessInfo.processInfo.systemUptime>=expiry)
                [NSApp terminate:nil];
        }];
        [NSApp run];
    }
    return 0;
}
