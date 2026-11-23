#!/usr/bin/env python3
"""Tests for make_chooser_patch.py. No firmware needed, except for the last two
tests, which are skipped when extracted/ (or liblzo2) is missing.

usage: python3 -I usb/patches/test_make_chooser_patch.py
"""
import ctypes
import ctypes.util
import importlib.util
import os
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location(
    "make_chooser_patch", os.path.join(HERE, "make_chooser_patch.py"))
mcp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mcp)

# what the stock lib holds from 0x27a22: bne 0x27a02, then the start of the
# "device is activited" debug log (movw r3,#0xb2a; movs r5,#1; strd r5,r3,[sp,#84];
# mov r1,r7; ldr r3,[pc,#..]; mov r0,r4; add r3,pc; str r3,[sp,#0x5c]; and two
# more ldr/add/str triples, up to 0x27a44)
STOCK = bytes.fromhex("eed1" "40f62a33" "0125" "cde91553" "3946" "af4b" "2046" "7b44" "1793"
                      "ae4b" "7b44" "1893" "ae4b" "7b44" "1993")
SIZE_CHECK_END = 0x27A44     # end of the size check and its padding
V1 = bytes.fromhex("eee7") + STOCK[2:]      # the first patch: b 0x27a02
# changeAADeviceConnectState(), the tapped phone is the active one, from 0x25dee:
# ldr.w r0,[r10,#0x2c] ; movs r1,#1 ; ldr r3,[r0] ; ldr.w r3,[r3,#0xc8] ; blx r3
# = pAaInstance->exit(1); then cmp r0,#0 ; beq.w 0x25fa4 (return 0)
EXIT_AT = 0x25DEE
STOCK_EXIT = bytes.fromhex("daf82c00" "0121" "0368" "d3f8c830" "9847")
# cmp r0,#0 ; beq.w 0x25fa4 ; then the error log's first instruction, movs r1,#1
STOCK_AFTER_EXIT = bytes.fromhex("0028" "00f0d180" "0121")
EXIT_END = EXIT_AT + len(STOCK_EXIT) + len(STOCK_AFTER_EXIT)     # 0x25e04
RULE_TRIGGER_ACTIVITY_PLT = 0x185AC   # AndroidAutoModuleImpl::ruleTriggerActivity(bool, RuleReason)
REAL_LIB = os.path.join(HERE, "../..", mcp.SRC)
LZO = ctypes.util.find_library("lzo2")
SQUASHFS_BLOCK = 32768       # make_spapp_image.sh: -b 32768


def lzo_size(block):
    """Length of BLOCK compressed the way make_spapp_image.sh's mksquashfs does
    (lzo1x_999, level 9)."""
    lzo = ctypes.CDLL(LZO)
    dst = ctypes.create_string_buffer(len(block) + len(block) // 16 + 67)
    dst_len = ctypes.c_size_t(0)
    work = ctypes.create_string_buffer(14 * 16384 * 2 * ctypes.sizeof(ctypes.c_void_p))
    rc = lzo.lzo1x_999_compress_level(
        block, ctypes.c_size_t(len(block)), dst, ctypes.byref(dst_len), work,
        None, ctypes.c_size_t(0), None, ctypes.c_int(9))
    assert rc == 0
    return dst_len.value


def blob(region=STOCK, size=0x28000, fill=0xAA, exit_call=STOCK_EXIT):
    """A fake lib: FILL everywhere, REGION and EXIT_CALL at the patch offsets."""
    data = bytearray([fill]) * size
    data[0x27A22:0x27A22 + len(region)] = region
    data[EXIT_AT:EXIT_AT + len(exit_call)] = exit_call
    data[EXIT_AT + len(STOCK_EXIT):EXIT_END] = STOCK_AFTER_EXIT
    return bytes(data)


def halfword(data, addr):
    return int.from_bytes(data[addr:addr + 2], "little")


def branch_target(data, addr):
    """Target of the 16-bit Thumb B or Bcc at ADDR (ARMv7-M encodings T1/T2)."""
    hw = halfword(data, addr)
    if hw >> 11 == 0b11100:                      # B <label>, imm11
        imm = hw & 0x7FF
        imm -= 0x800 if imm & 0x400 else 0
    elif hw >> 12 == 0b1101:                     # B<cond> <label>, imm8
        imm = hw & 0xFF
        imm -= 0x100 if imm & 0x80 else 0
    else:
        raise AssertionError(f"not a 16-bit branch at {addr:#x}: {hw:#06x}")
    return addr + 4 + imm * 2


def blx_target(data, addr):
    """Target of the 32-bit Thumb BLX (encoding T2, to ARM code) at ADDR."""
    hw1, hw2 = halfword(data, addr), halfword(data, addr + 2)
    if hw1 >> 11 != 0b11110 or hw2 & 0xD001 != 0xC000:
        raise AssertionError(f"not a blx at {addr:#x}: {hw1:#06x} {hw2:#06x}")
    s = hw1 >> 10 & 1
    i1 = 1 - ((hw2 >> 13 & 1) ^ s)
    i2 = 1 - ((hw2 >> 11 & 1) ^ s)
    imm = s << 24 | i1 << 23 | i2 << 22 | (hw1 & 0x3FF) << 12 | (hw2 >> 1 & 0x3FF) << 2
    imm -= 1 << 25 if s else 0
    return ((addr + 4) & ~3) + imm


class Patch(unittest.TestCase):
    def test_changes_bytes_only_inside_its_two_sites(self):
        before = blob()
        after = mcp.patch(before)
        self.assertEqual(len(after), len(before))
        changed = [i for i in range(len(before)) if before[i] != after[i]]
        allowed = set(range(0x27A24, SIZE_CHECK_END)) | set(range(EXIT_AT, EXIT_END))
        self.assertLessEqual(set(changed), allowed)
        # every byte of the size check and its padding differs from the fill
        self.assertLessEqual(set(range(0x27A24, SIZE_CHECK_END)), set(changed))

    def test_keeps_the_stock_branch_for_no_phone_active(self):
        after = mcp.patch(blob())
        self.assertEqual(halfword(after, 0x27A22), 0xD1EE)           # bne
        self.assertEqual(branch_target(after, 0x27A22), 0x27A02)

    def test_compares_the_online_count_with_one(self):
        after = mcp.patch(blob())
        # cmp.w r9, #1 (r9 = AOADeviceManager::size())
        self.assertEqual(after[0x27A24:0x27A28], bytes.fromhex("b9f1010f"))

    def test_two_or_more_online_takes_the_chooser_route(self):
        after = mcp.patch(blob())
        self.assertEqual(halfword(after, 0x27A28) >> 8, 0xDC)        # bgt
        self.assertEqual(branch_target(after, 0x27A28), 0x27A02)

    def test_one_online_returns_zero_like_stock(self):
        after = mcp.patch(blob())
        self.assertEqual(halfword(after, 0x27A2A), 0x2400)           # movs r4, #0
        self.assertEqual(branch_target(after, 0x27A2C), 0x27BF4)     # function exit

    def test_pads_the_unreachable_bytes_with_undefined_instructions(self):
        after = mcp.patch(blob())
        # udf #0 traps if anything ever jumps here; eleven of them here and one
        # at the other site keep the squashfs block's compressed length (see the
        # real-lib test below)
        self.assertEqual(after[0x27A2E:SIZE_CHECK_END], bytes.fromhex("00de") * 11)

    # --- tapping the phone that is already active -------------------------

    def test_active_phone_starts_the_aa_screen_instead_of_exiting(self):
        after = mcp.patch(blob())
        # the argument set-up activatedSuccess() uses for the same call
        self.assertEqual(halfword(after, EXIT_AT), 0x2201)           # movs r2, #1 (reason)
        self.assertEqual(halfword(after, EXIT_AT + 2), 0x4611)       # mov r1, r2  (start = true)
        self.assertEqual(halfword(after, EXIT_AT + 4), 0x4650)       # mov r0, r10 (this)
        self.assertEqual(blx_target(after, EXIT_AT + 6), RULE_TRIGGER_ACTIVITY_PLT)

    def test_active_phone_no_longer_calls_exit(self):
        after = mcp.patch(blob())
        # blx r3 (the virtual exit call) is gone from the replaced bytes
        halfwords = [halfword(after, a) for a in range(EXIT_AT, EXIT_AT + len(STOCK_EXIT), 2)]
        self.assertNotIn(0x4798, halfwords)

    def test_active_phone_reports_success_to_the_stock_code_after_it(self):
        after = mcp.patch(blob())
        self.assertEqual(halfword(after, EXIT_AT + 10), 0x2000)      # movs r0, #0
        tail = EXIT_AT + len(STOCK_EXIT)
        self.assertEqual(after[tail:tail + 6], STOCK_AFTER_EXIT[:6])   # cmp ; beq.w return
        # the branch is now always taken; what follows it is a trap
        self.assertEqual(halfword(after, tail + 6), 0xDE00)          # udf #0

    def test_refuses_a_lib_whose_exit_call_differs_from_stock(self):
        with self.assertRaises(ValueError):
            mcp.patch(blob(exit_call=bytes(len(STOCK_EXIT))))

    def test_writes_nothing_when_only_one_site_matches(self):
        # all or nothing: the first site is stock, the second is not
        with self.assertRaises(ValueError):
            mcp.patch(blob(exit_call=b"\x00\xbf" * 7))

    def test_refuses_a_lib_with_other_bytes_there(self):
        with self.assertRaises(ValueError):
            mcp.patch(blob(region=bytes(len(STOCK))))

    def test_refuses_a_lib_whose_padding_area_differs_from_stock(self):
        region = bytearray(STOCK)
        region[-1] ^= 0xFF
        with self.assertRaises(ValueError):
            mcp.patch(blob(region=bytes(region)))

    def test_refuses_a_lib_that_already_has_this_patch(self):
        with self.assertRaises(ValueError):
            mcp.patch(mcp.patch(blob()))

    def test_refuses_a_lib_with_the_first_patch(self):
        # the input must be the stock lib, not what the car ran before
        with self.assertRaises(ValueError):
            mcp.patch(blob(region=V1))

    def test_refuses_a_file_too_short_to_hold_the_function(self):
        with self.assertRaises(ValueError):
            mcp.patch(bytes(0x1000))

    @unittest.skipUnless(os.path.exists(REAL_LIB), "no extracted firmware")
    def test_the_real_lib_takes_the_patch(self):
        with open(REAL_LIB, "rb") as f:
            before = f.read()
        after = mcp.patch(before)
        changed = {i for i in range(len(before)) if before[i] != after[i]}
        self.assertLessEqual(changed, set(range(0x27A24, SIZE_CHECK_END)) | set(range(EXIT_AT, EXIT_END)))
        # both sites lie in the same 32 KiB squashfs block
        self.assertEqual({i // SQUASHFS_BLOCK for i in changed}, {0x27A24 // SQUASHFS_BLOCK})

    @unittest.skipUnless(os.path.exists(REAL_LIB) and LZO, "no extracted firmware or no liblzo2")
    def test_the_patched_block_compresses_to_the_stock_length(self):
        # Same length = nothing after it moves inside the squashfs image, so
        # flashing rewrites one erase block. One byte more and the file system's
        # tables and header move too (9 erase blocks, seen with no padding).
        with open(REAL_LIB, "rb") as f:
            before = f.read()
        after = mcp.patch(before)
        start = 0x27A24 // SQUASHFS_BLOCK * SQUASHFS_BLOCK
        cut = slice(start, start + SQUASHFS_BLOCK)
        self.assertEqual(lzo_size(after[cut]), lzo_size(before[cut]))


if __name__ == "__main__":
    unittest.main()
