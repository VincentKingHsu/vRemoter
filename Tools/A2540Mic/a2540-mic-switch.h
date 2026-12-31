#pragma once
// This is the two-byte Apple management feature used in the standalone
// microphone experiment. No writes to the other HID collections.
static IOReturn micSwitch(MicDevices *m, BOOL on) {
    uint8_t command[]={0x98,(uint8_t)on};
    IOReturn result=IOHIDDeviceSetReport(m->control,kIOHIDReportTypeFeature,0x98,command,2);
    printf("A2540 feature %s result=%08x\n",on ? "ON" : "OFF",result);
    return result;
}
