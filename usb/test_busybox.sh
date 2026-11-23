#!/bin/sh
# Runs every usb/*/test_*.sh inside busybox 1.29.3, the display's version, so
# shell, sed, grep and awk behave as they do on the display. (Run 7 failed on
# a BusyBox awk quirk that the tests on macOS could not see.)
#
# usage: sh usb/test_busybox.sh      (podman or docker; exit status 0 = all pass)

IMAGE=docker.io/library/busybox:1.29.3
USBDIR=$(cd "${0%/*}" && pwd)

if command -v podman >/dev/null 2>&1; then
	run=podman
elif command -v docker >/dev/null 2>&1; then
	run=docker
else
	echo "need podman or docker" >&2
	exit 2
fi

rc=0
for t in "$USBDIR"/*/test_*.sh; do
	dir=${t%/*}
	echo "=== ${dir##*/}/${t##*/} in $IMAGE"
	# self-bounded inside the container so a hang cannot wedge the run.
	# z: relabel the mount so SELinux (Fedora) lets the container read it;
	# without it every test fails with "Permission denied". Ignored on macOS.
	"$run" run --rm -v "$dir:/t:ro,z" "$IMAGE" \
		sh -c "timeout -t 200 sh /t/${t##*/}" || rc=1
done
exit $rc
