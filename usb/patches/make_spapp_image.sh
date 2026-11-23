#!/bin/sh
# Build the spapp partition image with the chooser patch (flashed 2026-11-23).
#
# usage: sh usb/patches/make_spapp_image.sh
#   in:  extracted/parts/spapp.img (stock, carved from ISPBOOOT.BIN)
#        usb/patches/libandroidautomodule.so (from make_chooser_patch.py)
#   out: usb/patches/spapp_stock.img, usb/patches/spapp_patched.img
#
# Needs squashfs-tools >= 4.6 (pseudo files) with lzo, and python3. No root:
# unsquashfs -pf dumps the whole filesystem (owners, modes, times, file data)
# into one pseudo file, the lib's bytes are swapped inside it, and mksquashfs
# rebuilds from it with the stock options. As a check of those options, the
# unmodified dump must rebuild to the stock image byte for byte.
set -eu
cd "$(dirname "$0")/../.."
STOCK=extracted/parts/spapp.img
LIB=extracted/fs/spapp/lib/module/libandroidautomodule.so
PATCHED_LIB=usb/patches/libandroidautomodule.so
STOCK_MD5=c86f4ed48fe6a56cc623543a51eab7c2
PATCHED_MD5=e271c4462fb9cd4c63af6ac8505476e3
# lzo1x_999 level 9, 32 KiB blocks, not exportable, image time of the release
OPTS="-comp lzo -Xalgorithm lzo1x_999 -Xcompression-level 9 -b 32768
-no-exports -noappend -mkfs-time 1770262022 -quiet -no-progress"

md5_of() { if command -v md5sum >/dev/null; then md5sum < "$1" | cut -d' ' -f1; else md5 -q "$1"; fi; }

[ "$(md5_of "$STOCK")" = "$STOCK_MD5" ] || { echo "unexpected $STOCK"; exit 1; }
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT

unsquashfs -pf "$W/stock.pf" "$STOCK" > /dev/null
# shellcheck disable=SC2086 # OPTS is a word list
mksquashfs - "$W/rebuilt.img" -pf "$W/stock.pf" $OPTS
cmp -s "$STOCK" "$W/rebuilt.img" || { echo "stock does not rebuild identically: options wrong"; exit 1; }

python3 - "$W/stock.pf" "$W/patched.pf" "$LIB" "$PATCHED_LIB" <<'EOF'
import sys
pf, out, lib, patched = sys.argv[1:]
data = bytearray(open(pf, "rb").read())
old, new = open(lib, "rb").read(), open(patched, "rb").read()
assert len(old) == len(new)
at = data.find(old)
assert at > 0 and data.find(old, at + 1) < 0, "stock lib must occur once"
data[at:at + len(old)] = new
open(out, "wb").write(data)
EOF
# shellcheck disable=SC2086
mksquashfs - "$W/patched.img" -pf "$W/patched.pf" $OPTS
got=$(md5_of "$W/patched.img")
[ "$got" = "$PATCHED_MD5" ] || { echo "patched image md5 is $got, expected $PATCHED_MD5"; exit 1; }

cp "$STOCK" usb/patches/spapp_stock.img
cp "$W/patched.img" usb/patches/spapp_patched.img
echo "ok: usb/patches/spapp_patched.img ($PATCHED_MD5), usb/patches/spapp_stock.img ($STOCK_MD5)"
