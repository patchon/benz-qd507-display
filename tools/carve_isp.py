"""Carve partitions out of a Sunplus ISPBOOOT.BIN using its eMMC ISP script.

usage: python3 -I carve_isp.py ISPBOOOT.BIN isp_script_emmc.txt OUTDIR
"""
import os
import re
import sys

img_path, script_path, out_dir = sys.argv[1:4]
os.makedirs(out_dir, exist_ok=True)

fatload = re.compile(r"fatload \S+ \S+ \S+ /ISPBOOOT\.BIN (0x[0-9a-fA-F]+) (0x[0-9a-fA-F]+)")
setblk = re.compile(r"ispsp set_emmc_blk (\S+) (0x[0-9a-fA-F]+)")

pending = None  # (size, offset) of last fatload
written = {}
with open(script_path) as f, open(img_path, "rb") as img:
    for line in f:
        line = line.strip()
        if line.startswith("echo verifying"):
            break
        m = fatload.search(line)
        if m:
            pending = (int(m.group(1), 16), int(m.group(2), 16))
            continue
        m = setblk.search(line)
        if m and pending:
            name = m.group(1).rstrip(".")
            blk = int(m.group(2), 16)
            size, off = pending
            img.seek(off)
            data = img.read(size)
            path = os.path.join(out_dir, name + ".img")
            mode = "r+b" if os.path.exists(path) else "wb"
            with open(path, mode) as out:
                out.seek(blk * 512)
                out.write(data)
            written[name] = written.get(name, 0) + size
            pending = None

for name, size in written.items():
    print(f"{name:14s} {size:#012x} ({size/1048576:.1f} MiB)")
