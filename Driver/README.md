# vRemote Driver HAL builder

vRemoter uses a separate two-channel loopback named `vRemoteDr 2ch`.
The build uses the locally installed `/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver`
as its input. The generated driver has its own executable and resources. It
does not forward audio to the original BlackHole device or change the system
default devices. Keep the original installation available for future builds.

## Local build and tests

Tested with universal BlackHole 2ch **0.7.1 (596)** and the macOS command line
tools (including Python 3, Clang, Swift, nm, otool and codesign). Run from
the project root without sudo.

```sh
./Driver/build-driver.sh
./Driver/install-driver.sh --check
./Scripts/test-audio-pipe.sh
```

The builder verifies a staged copy's signature, checks that the audio server
type points to exactly one `BlackHole_Create` factory, and replaces the factory
and type mapping together. It assigns bundle ID `audio.local.vRemoteDriver2chXX`
and factory UUID `B7C4C615-9E72-4C83-A329-71C4E50E4A91`. The equal-length
edits in `prepare-driver.py` change the name, box name, device UIDs and model
UID in each slice's string section. The original license stays in Resources.

Doubao can filter devices with virtual transport. The device reports
`usb ` while the outer Box retains `virt`. This is a software HAL plug-in.
The transport patch checks the function containing each constant independently
in arm64 and x86_64. In 0.7.1 the second constant belongs to the Box. Unknown
or ambiguous binary layouts fail the build. Other upstream versions need
separate verification.

After ad-hoc signing and verification, `verify-driver.c` loads the staged
factory in a private process, checks the actual device and stream properties,
and compares stereo samples written to and read back from the loopback. This
runs the native architecture without installing anything or capturing audio.
The Swift test separately exercises real mixing and resampling with synthetic
inputs. Neither test confirms system HAL registration or Doubao recording.

The verified output is `Driver/build/vRemoteDriver.driver`. Only successful
builds produce a matching `Driver/build/verified.sha256` for the installer.
Earlier bundles are retained under `Driver/build/previous.*/bundle`.
Do not install those copies. This project still uses binary patches. A
source build with equivalent identities and transport would be preferable
for long-term maintenance.

## Later installation and live checks

After reviewing the build, run `sudo ./Driver/install-driver.sh` from the
repository root to install just the verified bundle in
`/Library/Audio/Plug-Ins/HAL/vRemoteDriver.driver`. The installer checks the
receipt, signature and identifier, refuses to overwrite an existing driver,
and leaves Core Audio running. If the device does not appear, schedule an
audio service reload or Mac restart separately when interruption is acceptable.
The package postinstall and uninstall scripts have different restart behavior.

Once the new app build is running, it checks the exact UID `vRemoteDr2ch_UID`,
USB transport and matching stereo Float32 input/output streams. It follows
the device's sample rate and marks the driver ready only after an output
callback supplies writable buffers. It retries when the route changes or
callbacks stop. The app uses the enumerated UID directly because the 0.7.1
plug-in's internal UID translation rejects a CFString-sized qualifier.

In Doubao's input preferences select `vRemoteDr 2ch`. Leave macOS defaults
alone. Start a voice session, check the actual input in the console, then
test the Mac microphone alone, the remote alone, and both together. The
app intentionally sends silence outside an active voice session.
