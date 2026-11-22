#!/bin/sh
# Generate a patched bluetooth_config.xml that auto-connects TWO phones at boot,
# so the chooser can fire hands-free. Vendor config stays out of git; this
# regenerates the patched copy from the extracted original.
#
# usage: sh usb/patches/make_two_phone_config.sh [OUT]
#   OUT defaults to usb/patches/bluetooth_config.xml (gitignored)
#
# Changes (each a one-line value in <AutoConnConfig>):
#   AutoConnType        0 -> 1   enable display-initiated auto-connect of all
#                                bonded devices (0 = disabled in the shipped XML;
#                                confirm the RUNTIME value live first, see below)
#   AutoConnectDeviceNum 1 -> 2  pull in two phones, not one
#   AutoConnStopCond    1 -> 0   AUTO_CONN_ALL_CONNECTED: don't stop after the
#                                first phone connects
#
# Live test (needs the car + remote shell), WITHOUT rebooting the bt stack
# blindly:
#   1. Read the RUNTIME config the display actually uses:
#        remote.sh 'cat /tmp/sp/application/etc/bluetooth/bluetooth_config.xml'
#      and the live values it logged:
#        remote.sh '/usr/local/bin/logcat -d | grep AutoConnConfig'
#      If the runtime AutoConnType is already 1, leave it; only change the two
#      counts.
#   2. Put the patched file on the stick, bind-mount it over the original, and
#      restart the bt stack (or reboot with the stick so it binds early):
#        mount -o bind <stick>/bluetooth_config.xml \
#          /tmp/sp/application/etc/bluetooth/bluetooth_config.xml
#   3. Observe whether BOTH phones auto-connect, then whether tapping the AA
#      icon with two online shows the chooser (getAADevActivitedState -> 2).
SRC=extracted/fs/spapp/etc/bluetooth/bluetooth_config.xml
OUT=${1:-usb/patches/bluetooth_config.xml}
[ -f "$SRC" ] || { echo "run the extraction first; $SRC missing" >&2; exit 1; }
sed -E \
	-e 's#(<AutoConnType value = ")0("/>)#\11\2#' \
	-e 's#(<AutoConnectDeviceNum value = ")1("/>)#\12\2#' \
	-e 's#(<AutoConnStopCond value = ")1("/>)#\10\2#' \
	"$SRC" > "$OUT"
echo "wrote $OUT; changed lines:"
grep -nE 'AutoConnType|AutoConnectDeviceNum|AutoConnStopCond' "$OUT"
