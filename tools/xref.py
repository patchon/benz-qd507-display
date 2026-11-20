"""List which functions reference which C strings in an ARM Thumb PIC .so.

usage: python3 -I xref.py LIB.so [REGEX]

Scans the whole .text for the PIC idiom `ldr rX, [pc, #n]` ... `add rX, pc`
and prints "function<TAB>string" for every resolved string (optionally only
strings matching REGEX).
"""
import re
import subprocess
import sys

lib = sys.argv[1]
pat = re.compile(sys.argv[2]) if len(sys.argv) > 2 else None
data = open(lib, "rb").read()

SEGS = []
for line in subprocess.run(["readelf", "-lW", lib], capture_output=True,
                           text=True).stdout.splitlines():
    p = line.split()
    if p and p[0] == "LOAD":
        SEGS.append((int(p[1], 16), int(p[2], 16), int(p[4], 16)))


def off(va):
    for o, v, s in SEGS:
        if v <= va < v + s:
            return o + va - v
    return None


def cstr(va):
    o = off(va)
    if o is None:
        return None
    end = data.find(b"\0", o, o + 400)
    s = data[o:end]
    if len(s) >= 3 and all(32 <= c < 127 or c in (9, 10) for c in s):
        return s.decode()
    return None


dis = subprocess.run(
    ["llvm-objdump", "-d", "--demangle", "--no-show-raw-insn",
     "--triple=thumbv7-linux-gnueabihf", lib],
    capture_output=True, text=True).stdout

fn_re = re.compile(r"^[0-9a-f]+ <(.*)>:$")
ldr_re = re.compile(r"^\s*([0-9a-f]+):\s+ldr(?:\.w)?\s+(\w+), \[pc, #(-?0x[0-9a-f]+|-?\d+)\]")
add_re = re.compile(r"^\s*([0-9a-f]+):\s+add\s+(\w+), pc$")
fn, lit, seen = "?", {}, set()
for line in dis.splitlines():
    m = fn_re.match(line)
    if m:
        fn, lit = m.group(1), {}
        continue
    m = ldr_re.match(line)
    if m:
        a = int(m.group(1), 16)
        o = off(((a + 4) & ~3) + int(m.group(3), 0))
        if o is not None:
            lit[m.group(2)] = int.from_bytes(data[o:o + 4], "little")
        continue
    m = add_re.match(line)
    if m and m.group(2) in lit:
        a = int(m.group(1), 16)
        s = cstr((lit.pop(m.group(2)) + a + 4) & 0xFFFFFFFF)
        if s and (pat is None or pat.search(s)) and (fn, s) not in seen:
            seen.add((fn, s))
            print(f"{fn}\t{s!r}")
