"""Disassemble one Thumb function from an ARM PIC .so and annotate string refs.

usage: python3 -I dis.py LIB.so MANGLED_SYMBOL

Resolves the PIC idiom  `ldr rX, [pc, #n]` ... `add rX, pc`  into the C string
it points at, and prints only the interesting lines (calls, branches, strings).
"""
import re
import subprocess
import sys

lib, sym = sys.argv[1:3]

nm = subprocess.run(["nm", "-D", "-S", "--defined-only", lib],
                    capture_output=True, text=True).stdout
for line in nm.splitlines():
    parts = line.split()
    if len(parts) == 4 and parts[3] == sym:
        start = int(parts[0], 16) & ~1
        size = int(parts[1], 16)
        break
else:
    sys.exit("symbol not found")

data = open(lib, "rb").read()


def vaddr_to_off(va):
    # PT_LOAD segments of these libs map file offset == vaddr for the first
    # segment and a constant delta for the second; read it from readelf.
    for seg in SEGS:
        off, va0, fsz = seg
        if va0 <= va < va0 + fsz:
            return off + (va - va0)
    return None


SEGS = []
for line in subprocess.run(["readelf", "-lW", lib], capture_output=True,
                           text=True).stdout.splitlines():
    p = line.split()
    if p and p[0] == "LOAD":
        SEGS.append((int(p[1], 16), int(p[2], 16), int(p[4], 16)))


def cstr(va):
    off = vaddr_to_off(va)
    if off is None:
        return None
    end = data.find(b"\0", off, off + 300)
    s = data[off:end]
    if len(s) >= 3 and all(32 <= c < 127 or c in (9, 10) for c in s):
        return s.decode()
    return None


dis = subprocess.run(
    ["llvm-objdump", "-d", "--demangle", "--no-show-raw-insn",
     "--triple=thumbv7-linux-gnueabihf",
     f"--start-address={start:#x}", f"--stop-address={start + size:#x}", lib],
    capture_output=True, text=True).stdout

lit = {}
ldr_re = re.compile(r"^\s*([0-9a-f]+):\s+ldr(?:\.w)?\s+(r\d+|r8|r9|r10|r11|r12|lr), \[pc, #(-?(?:0x)?[0-9a-f]+)\]")
add_re = re.compile(r"^\s*([0-9a-f]+):\s+add\s+(r\d+|lr), pc")
for line in dis.splitlines():
    m = ldr_re.match(line)
    if m:
        a = int(m.group(1), 16)
        litva = ((a + 4) & ~3) + int(m.group(3), 0)
        off = vaddr_to_off(litva)
        if off is not None:
            lit[m.group(2)] = int.from_bytes(data[off:off + 4], "little")
        continue
    m = add_re.match(line)
    if m and m.group(2) in lit:
        a = int(m.group(1), 16)
        target = (lit.pop(m.group(2)) + a + 4) & 0xFFFFFFFF
        s = cstr(target)
        if s:
            print(f"{a:8x}:   STR  {s!r}")
        continue
    if re.search(r"\b(bl|blx|b\.w|cbz|cbnz|beq|bne|b)\b", line) and "<" in line:
        print(line.strip())
