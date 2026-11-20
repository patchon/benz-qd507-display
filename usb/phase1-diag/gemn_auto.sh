#!/bin/sh
# Phase 1: diagnostics for the two-phone Android Auto investigation.
#
# The display runs /gemn_auto.sh from the root of any inserted USB stick
# (rootfs/etc/usb_action_8368-U). By default this script only READS from the
# display and writes to the stick: system info, a logcat snapshot, then a live
# logcat capture for 20 minutes with Wi-Fi stations, dmesg and the AA device
# list (aacmd --getDeviceList) polled every minute (hostapd_cli only opens a
# short-lived client socket on tmpfs).
#
# Opt-in restart test: if the stick also holds a file named restart_launcher,
# then 3 minutes in the script ends the AA session (aacmd --AAstop) and
# restarts the Launcher once, with unchanged copies of the libraries a patch
# would replace bind-mounted from /tmp and its console output saved to
# launcher_console.txt (see restart_test). Nothing persists: a power cycle
# undoes it.
#
# Insert the stick before power-on: the script then starts ~9 s after boot and
# the capture covers which phone connects first. The clock reads 1970 until
# something sets it, so every stamp also carries seconds since boot.
#
# Output: <stick>/aa_diag_run<N>_<timestamp>/ ; DONE appears when finished. If
# power is cut first, the last line of heartbeat.txt shows how far it got.
# Test on a PC: sh usb/phase1-diag/test_gemn_auto.sh

USB="${0%/*}"
# Defaults are the display's; test_gemn_auto.sh overrides them to run this
# script against stub SDK tools with a short capture.
SDKBIN="${SDKBIN:-/usr/local/bin}"
CAPTURE_SECONDS="${CAPTURE_SECONDS:-1200}"
TICK_SECONDS="${TICK_SECONDS:-10}"
RESTART_AT_SECONDS="${RESTART_AT_SECONDS:-180}"
NET_EVERY_SECONDS=60
# what the two-phone patch replaces: the AA module and the home screen
PATCH_LIBS="/tmp/sp/application/lib/module/libandroidautomodule.so
/tmp/sp/application/lib/activity/default/libhomelauncher.so"
PATCH_DIR=/tmp/aa_patch

# exists GLOB: true if the glob matched something
exists() { [ -e "$1" ]; }

# "uptime=<seconds since boot> date=<wall clock>"
stamp() {
	echo "uptime=$(cut -d' ' -f1 /proc/uptime 2>/dev/null) date=$(date)"
}

# Phones join the display's SoftAP for wireless AA; hostapd logs to the
# console, not logcat, so poll its stations. The kernel ring buffer holds only
# a few KB (run 1's dmesg at 9 s had already lost early boot), so poll it too.
snapshot_live() {
	{ echo "=== $(stamp)"; cat /proc/net/arp; "$SDKBIN"/hostapd_cli -i wlan0 all_sta; } \
		>> "$OUT/net_live.txt" 2>&1
	{ echo "=== $(stamp)"; dmesg; } >> "$OUT/dmesg_live.txt" 2>&1
	aa_devices minute
}

# aa_devices LABEL: append aa_manager_service's view of the AA devices
# (online, active) to aa_devices.txt
aa_devices() {
	{ echo "=== $1 $(stamp)"; "$SDKBIN"/aacmd --getDeviceList; } >> "$OUT/aa_devices.txt" 2>&1
}

# stop_aa_session LOG: end the current AA session so the phone reconnects to
# the next Launcher. Run 2 showed that otherwise aa_accessory_service outlives
# the Launcher and the phone hangs on "connecting".
stop_aa_session() {
	"$SDKBIN"/aacmd --AAstop >> "$1" 2>&1
}

# take_flag FILE: true if FILE exists, after renaming it to FILE.done, so a
# reboot or the next power-on does not repeat what it asked for
take_flag() {
	[ -e "$1" ] && mv "$1" "$1.done"
}

# proc_umask STATUS_FILE: the Umask field of a /proc/PID/status file
proc_umask() {
	sed -n 's/^Umask:[[:space:]]*//p' "$1"
}

# start_with ENV_FILE ARGV_FILE LOG: run the command in ARGV_FILE (one
# argument per line) with exactly the environment in ENV_FILE (one VAR=value
# per line), output to LOG; prints its pid
start_with() {
	(
		set -f
		IFS='
'
		# shellcheck disable=SC2046 # one word per line is the point
		exec env -i $(cat "$1") $(cat "$2")
	) </dev/null >"$3" 2>&1 &
	echo $!
}

# stop_pid PID SECONDS: SIGTERM, then SIGKILL if PID still runs after
# SECONDS; true once it is gone
stop_pid() {
	waited=0
	kill "$1" 2>/dev/null
	while kill -0 "$1" 2>/dev/null; do
		if [ "$waited" -ge "$2" ]; then
			kill -9 "$1" 2>/dev/null
			sleep 1
			break
		fi
		sleep 1
		waited=$((waited + 1))
	done
	! kill -0 "$1" 2>/dev/null
}

# bind_copy LIB DIR: copy LIB into DIR and bind-mount the copy over LIB, the
# way a patched library will be put in place (gone at reboot)
bind_copy() {
	mkdir -p "$2" && cp "$1" "$2/" && mount -o bind "$2/${1##*/}" "$1"
}

# hold_launcher_name DIR BIN: start "DIR/Launcher/sleep 600" (BIN symlinked
# as sleep) and print its pid. devicewatcher reboots the display when
# "pgrep Launcher" finds nothing (every 5 s); busybox pgrep matches argv[0],
# so this keeps it satisfied while the real Launcher restarts.
hold_launcher_name() {
	mkdir -p "$1/Launcher" && ln -sf "$2" "$1/Launcher/sleep" || return 1
	"$1/Launcher/sleep" 600 </dev/null >/dev/null 2>&1 &
	echo $!
}

# The patch loop, once and with unchanged libraries: bind-mount copies over
# PATCH_LIBS, end the AA session, restart the Launcher with its own
# environment and argv, and record in restart.txt whether the new process
# mapped the copies. Bails out before touching AA or the Launcher if
# devicewatcher would not see the placeholder.
restart_test() {
	log=$OUT/restart.txt
	echo "restart test $(stamp)" >> "$log"
	pid=$(pidof Launcher)
	case $pid in
	'' | *' '*)
		echo "need exactly one Launcher, found '$pid': skipped" >> "$log"
		return ;;
	esac
	tr '\0' '\n' < /proc/"$pid"/environ > "$OUT/restart_env.txt"
	tr '\0' '\n' < /proc/"$pid"/cmdline > "$OUT/restart_argv.txt"
	mask=$(proc_umask /proc/"$pid"/status)

	for lib in $PATCH_LIBS; do
		bind_copy "$lib" "$PATCH_DIR" >> "$log" 2>&1 && echo "bound copy over $lib" >> "$log"
	done
	mount > "$OUT/mount_after_bind.txt" 2>&1

	hold=$(hold_launcher_name "$PATCH_DIR" /bin/busybox)
	sleep 1
	if ! pgrep Launcher | grep -qx "$hold"; then
		echo "pgrep Launcher does not list placeholder $hold: skipped, Launcher untouched" >> "$log"
		kill "$hold" 2>/dev/null
		return
	fi
	aa_devices "before AAstop"
	echo "aacmd --AAstop $(stamp)" >> "$log"
	stop_aa_session "$log"
	sleep 3
	aa_devices "after AAstop"
	echo "stopping Launcher $pid $(stamp)" >> "$log"
	if ! stop_pid "$pid" 10; then
		echo "Launcher $pid did not stop: not starting a second one" >> "$log"
		kill "$hold" 2>/dev/null
		return
	fi
	[ -n "$mask" ] && umask "$mask"
	new=$(start_with "$OUT/restart_env.txt" "$OUT/restart_argv.txt" "$OUT/launcher_console.txt")
	echo "started Launcher $new $(stamp)" >> "$log"
	sleep 5
	kill "$hold" 2>/dev/null
	sleep 25
	if kill -0 "$new" 2>/dev/null; then
		cat /proc/"$new"/maps > "$OUT/launcher_maps_restarted_$new.txt"
		aa_devices "30 s after restart"
		echo "Launcher $new alive after 30 s; library mappings (device 00:xx = copy):" >> "$log"
		grep -E 'libandroidautomodule|libhomelauncher' "$OUT/launcher_maps_restarted_$new.txt" \
			| grep ' r-xp ' >> "$log"
	else
		echo "Launcher $new died within 30 s; devicewatcher reboots the display" >> "$log"
	fi
}

collect() {
	echo "started $(stamp)" > "$OUT/STARTED"

	# --- static snapshot -------------------------------------------------
	cat /proc/version /proc/cpuinfo /proc/meminfo > "$OUT/sys.txt" 2>&1
	ps > "$OUT/ps.txt" 2>&1
	mount > "$OUT/mount.txt" 2>&1
	df > "$OUT/df.txt" 2>&1
	"$SDKBIN"/getprop > "$OUT/getprop.txt" 2>&1
	"$SDKBIN"/service list > "$OUT/service_list.txt" 2>&1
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
	"$SDKBIN"/logcat -d -v time > "$OUT/logcat_snapshot.txt" 2>&1
	sync

	# --- live capture ----------------------------------------------------
	"$SDKBIN"/logcat -v time > "$OUT/logcat_live.txt" 2>&1 &
	LC_PID=$!
	elapsed=0
	while [ "$elapsed" -lt "$CAPTURE_SECONDS" ]; do
		[ $((elapsed % NET_EVERY_SECONDS)) -eq 0 ] && snapshot_live
		if [ "$elapsed" -eq "$RESTART_AT_SECONDS" ] && take_flag "$USB/restart_launcher"; then
			restart_test &
		fi
		stamp >> "$OUT/heartbeat.txt"
		sleep "$TICK_SECONDS"
		elapsed=$((elapsed + TICK_SECONDS))
		sync
	done
	kill $LC_PID 2>/dev/null

	snapshot_live
	ps > "$OUT/ps_end.txt" 2>&1
	"$SDKBIN"/getprop > "$OUT/getprop_end.txt" 2>&1
	echo "finished $(stamp)" > "$OUT/DONE"
	sync
}

# test_gemn_auto.sh sources this file for its functions only
[ -n "${GEMN_LIB:-}" ] && return 0

# mdev starts this script with the bare kernel hotplug environment. Without
# init's LD_LIBRARY_PATH the SDK tools cannot find liblog.so/libcutils.so in
# /usr/local/lib; run 1 lost all logcat that way. Values from init.gui.rc.
export LD_LIBRARY_PATH=/media/flash/nvm/lib:/lib:/usr/lib:/usr/local/lib:/usr/local/qt/lib:/system/lib:/system/qt/lib:/application/lib:/apps/lib:/application/lib/module/default:/application/lib/module
export PATH=/media/flash/nvm/bin:/sbin:/usr/sbin:/bin:/usr/bin:/usr/local/bin:/usr/local/qt/bin:/application/bin:/apps/bin

# Every run at power-on gets about the same 1970 timestamp, so number the runs
# to never write into an earlier run's folder.
run=1
while exists "$USB"/aa_diag_run"$run"_*; do run=$((run + 1)); done
OUT="$USB/aa_diag_run${run}_$(date +%Y%m%d_%H%M%S)"
mkdir -p "$OUT" || exit 1

# Return to mdev immediately; do the work in the background.
collect </dev/null >/dev/null 2>&1 &
exit 0
