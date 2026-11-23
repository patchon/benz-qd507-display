#!/usr/bin/env python3
"""Patch libandroidautomodule.so so the phone chooser appears with two phones.

The vendor lib stays out of git; this regenerates the patched copy from the
extracted original.

usage: python3 -I usb/patches/make_chooser_patch.py [OUT]
  OUT defaults to usb/patches/libandroidautomodule.so (gitignored)
tests: python3 -I usb/patches/test_make_chooser_patch.py

It changes two places in class AndroidAutoModuleImpl.

1. getAADevActivitedState() @0x27918: show the chooser with two phones.
  It decides what the home screen does when the Android Auto icon is tapped
  (0 = a phone is active, open its screen; 2 = show the phone chooser;
  4 = handled, do nothing). When a phone is already active it returns 0 without
  looking at how many phones are online, so a waiting second phone is never
  offered.

  Stock, with r9 = AOADeviceManager::size() (phones online):
    27a22: d1ee       bne  0x27a02    ; no phone active -> the size-based logic
    27a24: ...        log "device is activited", then return 0
  Patched: the debug log's first 10 bytes become a size check.
    27a22: d1ee       bne  0x27a02    ; unchanged
    27a24: f1b9 0f01  cmp.w r9, #1
    27a28: dceb       bgt  0x27a02    ; >= 2 online -> size-based logic -> 2
    27a2a: 2400       movs r4, #0     ; else return 0, as stock
    27a2c: e0e2       b    0x27bf4    ; the function's exit
    27a2e: de00 x11   udf  #0         ; padding, never reached (see below)
  So the only case that behaves differently from stock is "a phone is active and
  two or more are online", which now returns 2. The home screen already shows the
  chooser for state 2 (ComDeviceSelect), so no other file changes.

2. changeAADeviceConnectState() @0x25b08: tapping the active phone opens it.
  This runs when a phone is tapped in the chooser. Stock: another phone ->
  switch to it; the phone that is already active -> end its session
  (pAaInstance->exit(1), a virtual call). With patch 1 the chooser is how you
  get back to Android Auto when two phones are online, so ending the session
  there is a trap. Patched, the active phone's row starts the Android Auto
  screen instead, with the call the module itself makes when a session has come
  up (activatedSuccess(): ruleTriggerActivity(true, 1), "Start androidauto
  Activity"), and reports success:
    25dee: 2201       movs r2, #1     ; RuleReason 1
    25df0: 4611       mov  r1, r2     ; start = true
    25df2: 4650       mov  r0, r10    ; this
    25df4: f7f2 ebda  blx  0x185ac    ; ruleTriggerActivity@plt
    25df8: 2000       movs r0, #0     ; "exit" succeeded
    25dfa: bf00       nop
    25dfc: 2800       cmp  r0, #0     ; stock from here: return 0
    25dfe: f000 80d1  beq.w 0x25fa4
    25e02: de00       udf  #0         ; was the error log, now never reached
  The log line before it still says "AA try to exit Device Name".

History: the first version (flashed 2026-11-23) was one byte, 0x27a23 d1 -> e7,
an unconditional `b 0x27a02`. It also sent "one phone, active" into the
size-based logic, which answers 4 there: after leaving Android Auto for the home
screen, the icon no longer opened it again.

Why the padding: spapp is a squashfs of lzo-compressed 32 KiB blocks, and both
places are in the same block. If that block's compressed length changes by one
byte, everything stored after it moves and flashing rewrites 9 erase blocks (the
file system's tables and header among them) instead of 1. The bytes after each
piece of new code are unreachable (nothing else branches into them, checked in
the disassembly), so they are free: `udf #0`, an instruction that traps if it is
ever executed, 11 times after the first and once after the second, brings the
block back to exactly the stock compressed length. Other counts mostly do not.
If any code byte changes, redo that search
(test_the_patched_block_compresses_to_the_stock_length tells you when).

Revert: bind-mount the original back, or reboot (bind mounts don't persist).
"""
import sys

SRC = "extracted/fs/spapp/lib/module/libandroidautomodule.so"
UDF = bytes.fromhex("00de")                       # udf #0

# Each site: (file offset == vaddr, stock bytes, new bytes).
SITES = (
    (   # getAADevActivitedState(): bne 0x27a02, then the start of the debug log
        0x27A22,
        bytes.fromhex("eed1"
                      "40f62a33" "0125" "cde91553" "3946" "af4b" "2046" "7b44" "1793"
                      "ae4b" "7b44" "1893" "ae4b" "7b44" "1993"),
        bytes.fromhex("eed1"                      # bne 0x27a02, kept
                      "b9f1010f" "ebdc" "0024" "e2e0") + UDF * 11,
    ),
    (   # changeAADeviceConnectState(): pAaInstance->exit(1), cmp, beq.w, movs r1,#1
        0x25DEE,
        bytes.fromhex("daf82c00" "0121" "0368" "d3f8c830" "9847"
                      "0028" "00f0d180" "0121"),
        bytes.fromhex("0122" "1146" "5046" "f2f7daeb" "0020" "00bf"
                      "0028" "00f0d180") + UDF,   # cmp, beq.w kept
    ),
)
assert all(len(orig) == len(new) for _, orig, new in SITES)


def patch(data):
    """Return DATA (the stock lib's bytes) with the chooser patch applied.

    Raises ValueError unless the bytes at every site are exactly the stock
    ones, so a wrong file, another firmware version or an already patched lib
    is never written out. All sites are checked before anything is changed.
    """
    for off, orig, new in SITES:
        have = bytes(data[off:off + len(orig)])
        if have == new:
            raise ValueError(f"already patched at {off:#x}")
        if have != orig:
            raise ValueError(
                f"unexpected bytes at {off:#x}: {have.hex()} "
                f"(expected {orig.hex()}); wrong file or version")
    out = bytearray(data)
    for off, _, new in SITES:
        out[off:off + len(new)] = new
    return bytes(out)


def main(argv):
    out = argv[1] if len(argv) > 1 else "usb/patches/libandroidautomodule.so"
    with open(SRC, "rb") as f:
        data = f.read()
    try:
        patched = patch(data)
    except ValueError as e:
        sys.exit(str(e))
    with open(out, "wb") as f:
        f.write(patched)
    print(f"wrote {out}")
    for off, orig, new in SITES:
        print(f"  {off:#x}: {orig.hex()}\n  {'':>{len(hex(off))}}-> {new.hex()}")


if __name__ == "__main__":
    main(sys.argv)
