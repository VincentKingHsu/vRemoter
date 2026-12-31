// Shared by the CLI and the visual simulator. Only discovery and a
// single-device touch callback are exposed. Never open an HID manager.
#ifndef A2540_DEVICE_H
#define A2540_DEVICE_H
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

// Private MultitouchSupport ABI. Only the leading fields of one contact
// are needed. Never walk an array using this partial record's size.
typedef struct {
    int32_t frame;
    double timestamp;
    int32_t path, state, finger, hand;
    float x, y;
} ContactPrefix;
_Static_assert(offsetof(ContactPrefix, state) == 20 && offsetof(ContactPrefix, x) == 32,
               "Unexpected contact layout");

typedef CFTypeRef Device;
typedef void (*FrameCallback)(Device, const void *, size_t, double, size_t, void *);
static CFArrayRef (*MTDeviceCreateList)(void);
static bool (*MTDeviceIsBuiltIn)(Device);
static io_service_t (*MTDeviceGetService)(Device);
static void (*MTRegisterContactFrameCallbackWithRefcon)(Device, FrameCallback, void *);
static void (*MTUnregisterContactFrameCallback)(Device, FrameCallback);
static int32_t (*MTDeviceStart)(Device, int);
static int32_t (*MTDeviceStop)(Device);

static bool loadAPI(void) {
    void *library = dlopen("/System/Library/PrivateFrameworks/"
                           "MultitouchSupport.framework/MultitouchSupport", RTLD_LOCAL | RTLD_NOW);
    if (!library) {
        fprintf(stderr, "MultitouchSupport unavailable: %s\n", dlerror());
        return false;
    }
#define RESOLVE(symbol) do {                                             \
    symbol = dlsym(library, #symbol);                                    \
    if (!symbol) { fprintf(stderr, "Missing %s\n", #symbol); return false; } \
} while (0)
    RESOLVE(MTDeviceCreateList);
    RESOLVE(MTDeviceIsBuiltIn);
    RESOLVE(MTDeviceGetService);
    RESOLVE(MTRegisterContactFrameCallbackWithRefcon);
    RESOLVE(MTUnregisterContactFrameCallback);
    RESOLVE(MTDeviceStart);
    RESOLVE(MTDeviceStop);
#undef RESOLVE
    return true;
}

static bool propertyEquals(io_registry_entry_t node, CFStringRef key, CFTypeRef expected) {
    CFTypeRef value = IORegistryEntryCreateCFProperty(node, key, kCFAllocatorDefault, 0);
    if (!value) return false;
    bool equal = CFEqual(value, expected);
    CFRelease(value);
    return equal;
}

static bool numberEquals(io_registry_entry_t node, CFStringRef key, int expected) {
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberIntType, &expected);
    bool equal = propertyEquals(node, key, number);
    CFRelease(number);
    return equal;
}

// The MT child lacks VendorID. Require every identifier on the SAME
// underlying HID device. Never use list order, device names or pad size.
static bool isRemoteTouch(Device device) {
    io_registry_entry_t node = MTDeviceGetService(device); // borrowed
    if (!node || IOObjectRetain(node) != KERN_SUCCESS) return false;
    for (int depth = 0; depth < 6; ++depth) {
        if (IOObjectConformsTo(node, "IOHIDDevice")) {
            bool match = numberEquals(node, CFSTR("VendorID"), 0x004c) &&
                         numberEquals(node, CFSTR("ProductID"), 0x0314) &&
                         propertyEquals(node, CFSTR("Transport"), CFSTR("Bluetooth Low Energy")) &&
                         numberEquals(node, CFSTR("bInterfaceNumber"), 1) &&
                         numberEquals(node, CFSTR("PrimaryUsagePage"), 0x0d) &&
                         numberEquals(node, CFSTR("PrimaryUsage"), 1);
            IOObjectRelease(node);
            return match;
        }
        io_registry_entry_t parent = IO_OBJECT_NULL;
        kern_return_t result = IORegistryEntryGetParentEntry(node, kIOServicePlane, &parent);
        IOObjectRelease(node);
        if (result != KERN_SUCCESS) return false;
        node = parent;
    }
    IOObjectRelease(node);
    return false;
}

// On success the caller owns one reference to the unique match.
static int copyRemoteTouch(Device *out) {
    *out = NULL;
    if (!loadAPI()) return 1;
    CFArrayRef devices = MTDeviceCreateList();
    if (!devices) {
        fprintf(stderr, "Could not enumerate multitouch devices.\n");
        return 1;
    }
    Device target = NULL;
    CFIndex total = CFArrayGetCount(devices), builtIn = 0, matches = 0;
    for (CFIndex i = 0; i < total; ++i) {
        Device device = CFArrayGetValueAtIndex(devices, i);
        if (MTDeviceIsBuiltIn(device)) {
            builtIn++;
        } else if (isRemoteTouch(device)) {
            matches++;
            target = device;
        }
    }
    printf("MT devices=%ld built-in excluded=%ld A2540 touch matches=%ld\n", total, builtIn, matches);
    if (matches == 1) {
        *out = CFRetain(target);
        puts("Matched BLE 004C:0314 interface 1, Digitizer 0D:01.");
    } else {
        fprintf(stderr, "No unique A2540 touch interface. No listener started.\n");
    }
    CFRelease(devices);
    return *out ? 0 : 2;
}
#endif
