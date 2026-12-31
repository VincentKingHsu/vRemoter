import Foundation

var router = SiriMouseButtons()
var input = SiriRemoteInput<Int>()
var sent = [String]()
var events = [String]()
var short = false
var version = "first"
#if VR_DEV_VOICE
assert(!input.onlySiriHeld)
assert(input.changed(.voice, on: 1, value: 1) && input.onlySiriHeld)
assert(!input.changed(.voice, on: 2, value: 1) && input.onlySiriHeld)
assert(input.changed(.select, on: 1, value: 1) && !input.onlySiriHeld)
assert(input.changed(.select, on: 1, value: 0) && input.onlySiriHeld)
assert(!input.changed(.voice, on: 1, value: 0) && input.onlySiriHeld)
assert(input.changed(.voice, on: 2, value: 0) && input.isIdle && !input.onlySiriHeld)
#endif
@discardableResult
func send(_ button: SiriRemoteButton, _ down: Bool, center: Bool = true, shortcuts: Bool = true) -> Bool {
    router.handle(button, down: down, center: center, shortcuts: shortcuts, original: {
        let name = version
        return { events.append("\(name)-\(button)-\($0)") }
    }, send: { key, down in
        sent.append("\(key)-\(down)")
        return !down && short
    })
}

for key in SiriRemoteButton.allCases {
    assert(!send(key, true, center: false, shortcuts: false))
    assert(!send(key, false, center: false, shortcuts: false))
    if ![.select, .back, .tv].contains(key) {
        assert(!send(key, true))
        assert(!send(key, false))
    }
}
assert(sent.isEmpty && events.isEmpty && input.isIdle)
for (device, down) in [(1,true),(2,true),(1,false),(2,false)] {
    if input.changed(.select, on: device, value: down ? 1 : 0) {
        assert(send(.select, down))
    }
}
assert(input.isIdle && sent == ["center-true", "center-false"] && events.isEmpty)
short = true
send(.tv,true)
version = "edited"
send(.tv,false)
assert(events == ["first-tv-true","first-tv-false"])
events.removeAll()
send(.back,true)
router.cancel()
assert(!send(.back,false))
send(.back,true)
send(.tv,true)
send(.tv,false)
send(.back,false)
send(.back,true)
send(.voice,true)
send(.voice,false)
send(.back,false)
assert(events.isEmpty)
short = false
send(.back,true)
send(.back,false)
send(.tv,true)
send(.tv,false)
assert(events.isEmpty)
print("PASS: A2540 key ownership, mirrored reports, reserved keys, original short action, long holds and cancellation")
