#!/usr/bin/env python3
"""Patch libandroidautomodule.so so the phone chooser appears with two phones.

The vendor lib stays out of git; this regenerates the patched copy from the
extracted original.

usage: python3 -I usb/patches/make_chooser_patch.py [OUT]
  OUT defaults to usb/patches/libandroidautomodule.so (gitignored)

What it changes (one byte):
  AndroidAutoModuleImpl::getAADevActivitedState() @0x27918 decides what the home
  screen does when the Android Auto icon is tapped (0 = a phone is active, go to
  it; 2 = show the phone chooser; 4 = single phone, auto-start it). When a phone
  is already active it returns 0, so a waiting second phone is never offered.

  At vaddr 0x27a22 the "a phone is active" case ends in `bne 0x27a02` (d1 ee),
  which otherwise falls through to `return 0`. Flipping it to an unconditional
  `b 0x27a02` (e7 ee) routes the active case into the size-based logic instead:
    - two phones online  -> returns 2 -> chooser (what we want)
    - one phone active   -> treated as the single-phone case (goes to AA)
  The home screen already shows the chooser for state 2 (ComDeviceSelect), so no
  other file changes.

  Only the high byte of the halfword changes: 0x27a23  d1 -> e7
  (little-endian halfword d1ee -> e7ee). Confirmed on hardware: without a patch,
  tapping AA with a second phone pending just returns to the first phone.

Revert: bind-mount the original back, or reboot (bind mounts don't persist).
Test live: bind-mount this over the original, restart the Launcher, tap AA with
two phones connected -> the chooser should appear.
"""
import sys

SRC = "extracted/fs/spapp/lib/module/libandroidautomodule.so"
OFF = 0x27A22            # file offset == vaddr (first LOAD maps 1:1)
ORIG = bytes((0xEE, 0xD1))   # d1ee = bne 0x27a02  (little-endian in file)
NEW = bytes((0xEE, 0xE7))    # e7ee = b   0x27a02

out = sys.argv[1] if len(sys.argv) > 1 else "usb/patches/libandroidautomodule.so"

data = bytearray(open(SRC, "rb").read())
have = bytes(data[OFF:OFF + 2])
if have == NEW:
    sys.exit("already patched")
if have != ORIG:
    sys.exit(f"unexpected bytes at {OFF:#x}: {have.hex()} (expected {ORIG.hex()}); "
             "wrong file or version")
data[OFF:OFF + 2] = NEW
with open(out, "wb") as f:
    f.write(data)
print(f"wrote {out}")
print(f"  {OFF:#x}: {ORIG.hex()} -> {NEW.hex()}  (bne 0x27a02 -> b 0x27a02)")
