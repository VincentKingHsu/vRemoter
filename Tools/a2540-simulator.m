// macOS AppKit viewer. Build and launch using Tools/A2540-Simulator.command.
// Starts in preview. Real movement requires an explicit foreground toggle.
// Single clicks, wheel lines and left drags each require explicit opt-in.
#include "a2540-mouse-runtime.h"

int main(int argc, char **argv) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        BOOL preview = argc == 3 && !strcmp(argv[1], "--preview");
        BOOL demo = argc == 2 && !strcmp(argv[1], "--demo");
        long seconds = 0;
        if (argc == 3 && !strcmp(argv[1], "--seconds")) {
            char *end;
            seconds = strtol(argv[2], &end, 10);
            if (*end || seconds < 1 || seconds > 600) seconds = 0;
        }
        if (argc != 1 && !preview && !demo && !seconds) {
            fprintf(stderr,"Usage: %s [--demo | --seconds 1..600 | --preview file.png]\n",argv[0]);
            return 64;
        }
        signal(SIGINT,stopOnSignal);
        signal(SIGTERM,stopOnSignal);
        signal(SIGHUP,stopOnSignal);
        signal(SIGPIPE,SIG_IGN);
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:preview ? NSApplicationActivationPolicyProhibited
                                           : NSApplicationActivationPolicyRegular];
        NSRect r = NSMakeRect(0,0,viewWidth,viewHeight);
        NSWindow *window = [[TestWindow alloc] initWithContentRect:r
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
            backing:NSBackingStoreBuffered defer:NO];
        window.releasedWhenClosed = NO;
        window.title = @"A2540  ·  手势防误触与跨应用拖拽测试";
        window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        viewer = [[Simulator alloc] initWithFrame:r];
        window.contentView = viewer;
        window.delegate = viewer;
        [window center];
        if (preview || demo) [viewer demonstrate];
        if (preview) {
            // Render this view only, with generated data. Never capture the desktop.
            [window display];
            NSBitmapImageRep *rep = [viewer bitmapImageRepForCachingDisplayInRect:r];
            [viewer cacheDisplayInRect:r toBitmapImageRep:rep];
            NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            return [png writeToFile:[NSString stringWithUTF8String:argv[2]]
                              options:NSDataWritingWithoutOverwriting error:NULL] ? 0 : 1;
        }
        NSMenu *bar = [NSMenu new];
        NSMenuItem *item = [bar addItemWithTitle:@"" action:nil keyEquivalent:@""];
        item.submenu = [NSMenu new];
        [item.submenu addItemWithTitle:@"退出模拟器" action:@selector(terminate:) keyEquivalent:@"q"];
        NSApp.mainMenu = bar;
        [window makeKeyAndOrderFront:nil];
        if (@available(macOS 14.0, *)) [NSApp activate];
        else [NSApp activateIgnoringOtherApps:YES];
        [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationWillTerminateNotification
            object:nil queue:nil usingBlock:^(NSNotification *n) { (void)n; [viewer disconnect]; }];
        [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationWillResignActiveNotification
            object:nil queue:nil usingBlock:^(NSNotification *n) { (void)n; [viewer resignApp]; }];
        [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceDidActivateApplicationNotification
            object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
                (void)n; [viewer checkActiveApp];
            }];
        [NSDistributedNotificationCenter.defaultCenter addObserverForName:@"com.apple.screenIsLocked"
            object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
                (void)n; [viewer pauseInput];
            }];
        [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidHideNotification
            object:nil queue:nil usingBlock:^(NSNotification *n) {
                (void)n; [viewer stopPointer];
            }];
        for (NSString *name in @[NSWorkspaceWillSleepNotification,NSWorkspaceSessionDidResignActiveNotification,
                                 NSWorkspaceScreensDidSleepNotification]) {
            [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:name object:nil
                queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
                    (void)n; [viewer stopPointer];
                }];
        }
        if (!demo) [viewer connect];
        NSTimer *guard = [NSTimer timerWithTimeInterval:.25 repeats:YES
            block:^(NSTimer *timer) { (void)timer; [viewer tick]; }];
        [NSRunLoop.mainRunLoop addTimer:guard forMode:NSRunLoopCommonModes];
        if (seconds) [NSTimer scheduledTimerWithTimeInterval:seconds repeats:NO
            block:^(NSTimer *timer) { (void)timer; [NSApp terminate:nil]; }];
        [NSApp run];
    }
    return 0;
}
