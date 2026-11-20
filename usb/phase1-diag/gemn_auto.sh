#!/bin/sh
# Phase 1: read-only diagnostics for the two-phone Android Auto investigation.
#
# The display runs /gemn_auto.sh from the root of any inserted USB stick
# (rootfs/etc/usb_action_8368-U). This script only READS from the display and
# writes to the stick: system info, a logcat snapshot, then a live logcat
# capture for 20 minutes. Nothing on the display is modified.
#
# Output: <stick>/aa_diag_<timestamp>/ ; a file DONE appears when finished.

USB="${0%/*}"
OUT="$USB/aa_diag_$(date +%Y%m%d_%H%M%S)"
LOGCAT=/usr/local/bin/logcat
CAPTURE_SECONDS=1200

collect() {
	mkdir -p "$OUT" || exit 1
	echo "started $(date)" > "$OUT/STARTED"

	# --- static snapshot -------------------------------------------------
	cat /proc/version /proc/cpuinfo /proc/meminfo > "$OUT/sys.txt" 2>&1
	ps > "$OUT/ps.txt" 2>&1
	mount > "$OUT/mount.txt" 2>&1
	df > "$OUT/df.txt" 2>&1
	/usr/local/bin/getprop > "$OUT/getprop.txt" 2>&1
	/usr/local/bin/service list > "$OUT/service_list.txt" 2>&1
	dmesg > "$OUT/dmesg.txt" 2>&1

	for p in $(pidof Launcher); do
		tr '\0' '\n' < /proc/"$p"/environ > "$OUT/launcher_env_$p.txt" 2>&1
		tr '\0' ' ' < /proc/"$p"/cmdline > "$OUT/launcher_cmdline_$p.txt" 2>&1
		ls -l /proc/"$p"/fd > "$OUT/launcher_fd_$p.txt" 2>&1
		cat /proc/"$p"/maps > "$OUT/launcher_maps_$p.txt" 2>&1
		ls /proc/"$p"/task > "$OUT/launcher_threads_$p.txt" 2>&1
	done

	# names and sizes only; contents (phonebook, link keys) are not copied
	ls -laR /media/flash/nvm > "$OUT/nvm_listing.txt" 2>&1
	ls -la /tmp /tmp/sp /tmp/sp/log > "$OUT/tmp_listing.txt" 2>&1

	# everything the log ring buffers still hold (may include boot)
	$LOGCAT -d -v time > "$OUT/logcat_snapshot.txt" 2>&1
	sync

	# --- live capture ----------------------------------------------------
	$LOGCAT -v time > "$OUT/logcat_live.txt" 2>&1 &
	LC_PID=$!
	elapsed=0
	while [ $elapsed -lt $CAPTURE_SECONDS ]; do
		sleep 10
		elapsed=$((elapsed + 10))
		sync
	done
	kill $LC_PID 2>/dev/null

	ps > "$OUT/ps_end.txt" 2>&1
	echo "finished $(date)" > "$OUT/DONE"
	sync
}

# Return to mdev immediately; do the work in the background.
collect </dev/null >/dev/null 2>&1 &
exit 0
