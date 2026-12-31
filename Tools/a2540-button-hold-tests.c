#include "a2540-button-hold.h"
#include <assert.h>
#include <stdio.h>

int main(void) {
    ButtonHold h={0};
    for (HoldAction action=HoldCopy;action<=HoldPaste;action++) {
        assert(!holdChange(&h,action,0,0,true));
        assert(!holdChange(&h,action,1,0,true));
        assert(!holdChange(&h,action,0,.649,true));
        assert(!holdChange(&h,action,1,0,true));
        assert(!holdChange(&h,action,1,.4,true));
        assert(holdChange(&h,action,0,.65,true)==action);
        assert(!holdChange(&h,action,0,.8,true));
        assert(!holdChange(&h,action,1,1,true));
        assert(!holdChange(&h,action,0,5.01,true));
        assert(!holdChange(&h,action,1,6,false));
        assert(!holdChange(&h,action,0,7,true));
        assert(!holdChange(&h,action,1,8,true));
        assert(!holdChange(&h,action,0,9,false));
        assert(!holdChange(&h,action,1,10,true));
        assert(!holdChange(&h,action,2,10.5,true));
        assert(!holdChange(&h,action,0,11,true));
        assert(!holdChange(&h,action,1,NAN,true));
        assert(!holdChange(&h,action,0,13,true));
        assert(!h.pressed && !h.pending);
    }
    assert(!holdChange(&h,HoldCopy,1,1,true));
    assert(!holdChange(&h,HoldPaste,1,1.1,true));
    assert(!holdChange(&h,HoldCopy,0,2,true));
    assert(!holdChange(&h,HoldPaste,0,2.1,true));
    assert(!h.pressed && !h.pending);
    puts("Hold checks passed: release once, short, repeat, overlap, timeout, stale, invalid.");
}
