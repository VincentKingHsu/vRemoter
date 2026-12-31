"""Edit only a staged universal BlackHole 2ch bundle. Never guess patch offsets."""
import plistlib
import re
import struct
import subprocess
import sys
from pathlib import Path
from uuid import UUID

PLUGIN = "443ABAB8-E7B3-491A-B985-BEB9187030DB"
FACTORY = "B7C4C615-9E72-4C83-A329-71C4E50E4A91"
ORIGINAL = "audio.existential.BlackHole2ch"
BUNDLE = "audio.local.vRemoteDriver2chXX"
# Little-endian 'virt' and 'usb ' immediates. On arm64 these are mov/movk w8.
TRANSPORT = {
    0x01000007: ("x86_64", b"triv", b" bsu"),
    0x0100000C: ("arm64", bytes.fromhex("884e8e5228cdae72"), bytes.fromhex("08448c5268aeae72")),
}


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def patch_slice(executable, data, cpu):
    arch, virtual, usb = TRANSPORT[cpu]
    layout = subprocess.check_output(["otool", "-arch", arch, "-l", executable], text=True)
    symbols = subprocess.check_output(["nm", "-arch", arch, "-n", executable], text=True)

    def section(name):
        match = re.search(
            rf"sectname {name}\s+segname __TEXT\s+addr (\w+)\s+size (\w+)\s+offset (\d+)",
            layout,
        )
        require(match, f"{arch}: missing __TEXT,{name}")
        address, size, offset = (int(value, 0) for value in match.groups())
        require(offset + size <= len(data), f"{arch}: invalid {name}")
        return address, offset, offset + size

    _, start, end = section("__cstring")
    strings = data[start:end]
    for source, target in [
        (ORIGINAL, BUNDLE),
        ("BlackHole Box", "vRemoteDr Box"),
        ("BlackHole%ich_UID", "vRemoteDr%ich_UID"),
        ("BlackHole%ich_2_UID", "vRemoteDr%ich_2_UID"),
        ("BlackHole%ich_ModelUID", "vRemoteDr%ich_ModelUID"),
        ("BlackHole %ich", "vRemoteDr %ich"),
        ("BlackHole %ich 2", "vRemoteDr %ich 2"),
    ]:
        old, new = (value.encode("ascii") + b"\0" for value in (source, target))
        require(len(old) == len(new) and strings.count(old) == 1,
                f"{arch}: unexpected string layout for {source}")
        strings = strings.replace(old, new)
    data[start:end] = strings

    # In 0.7.1 the device getter is inlined into GetPropertyData. The second
    # 'virt' belongs to the Box. Determine ownership by symbol, never ordinal.
    address, start, end = section("__text")
    functions = [(int(value, 16), name) for value, name in
                 re.findall(r"^([0-9a-fA-F]+) [tT] (\S+)$", symbols, re.M)]
    sites = {}
    for match in re.finditer(re.escape(virtual), data[start:end]):
        pc = address + match.start()
        owner = next((name for addr, name in reversed(functions) if addr <= pc), None)
        require(owner and owner not in sites, f"{arch}: ambiguous transport at {pc:#x}")
        sites[owner] = start + match.start()
    box = sites.pop("_BlackHole_GetBoxPropertyData", None)
    require(box is not None and len(sites) == 1, f"{arch}: cannot distinguish Box and Device")
    owner, pos = sites.popitem()
    require(owner in ("_BlackHole_GetDevicePropertyData", "_BlackHole_GetPropertyData"),
            f"{arch}: unexpected transport owner {owner}")
    data[pos:pos + len(virtual)] = usb
    print(f"{arch}: Device {pos:#x} -> USB, Box {box:#x} remains virtual")
    return data


def prepare(contents):
    require(contents.resolve().parent.name == "vRemoteDriver.driver" and
            not any(p.is_symlink() for p in contents.rglob("*")),
            "Expected a staged vRemoteDriver.driver copy without symlinks")
    plist = contents / "Info.plist"
    info = plistlib.loads(plist.read_bytes())
    require(info["CFBundleIdentifier"] == ORIGINAL and info["CFBundleExecutable"] == "BlackHole",
            "Expected BlackHole 2ch")
    factories = info["CFPlugInFactories"]
    types = info["CFPlugInTypes"]
    ids = types.get(PLUGIN, [])
    require(isinstance(ids, list) and len(ids) == 1 and
            factories == {ids[0]: "BlackHole_Create"} and len(types) == 1,
            "Expected exactly one BlackHole_Create audio server factory")
    require(UUID(ids[0]) != UUID(FACTORY), "Factory collision")
    print(f"BlackHole {info['CFBundleShortVersionString']} ({info['CFBundleVersion']}), "
          f"factory {ids[0]} -> {FACTORY}")
    info.update(CFBundleIdentifier=BUNDLE, CFBundleName="vRemote Driver",
                CFPlugInFactories={FACTORY: "BlackHole_Create"}, CFPlugInTypes={PLUGIN: [FACTORY]})

    executable = contents / "MacOS/BlackHole"
    data = bytearray(executable.read_bytes())
    magic, count = struct.unpack_from(">II", data)
    require(magic == 0xCAFEBABE and count == 2, "Expected a universal 2-slice Mach-O")
    seen = set()
    for index in range(count):
        cpu, _, offset, size, _ = struct.unpack_from(">5I", data, 8 + index * 20)
        require(cpu in TRANSPORT and cpu not in seen and offset + size <= len(data),
                "Unexpected Mach-O slice")
        seen.add(cpu)
        data[offset:offset + size] = patch_slice(executable, data[offset:offset + size], cpu)
    executable.write_bytes(data)
    plist.write_bytes(plistlib.dumps(info))


if __name__ == "__main__":
    prepare(Path(sys.argv[1]) / "Contents")
