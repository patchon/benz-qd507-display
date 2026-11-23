#!/bin/sh
# Phase 1: diagnostics for the two-phone Android Auto investigation.
#
# The display runs /gemn_auto.sh from the root of any inserted USB stick
# (rootfs/etc/usb_action_8368-U). By default this script only READS from the
# display and writes to the stick: system info, a logcat snapshot, then a live
# logcat capture for 13 minutes with Wi-Fi stations, dmesg and the Bluetooth
# state of every paired phone polled every minute (read-only binder queries;
# hostapd_cli only opens a short-lived client socket on tmpfs).
#
# Opt-in steps, each run once and only if the stick holds its flag file
# (renamed to .done first):
#   connect_second_phone  2.5 min in: while one phone is connected, ask
#                         bluetooth_server to connect the other paired phone
#                         (second_phone_test)
#   patch_chooser         at boot: bind-mount the chooser-patched
#                         libandroidautomodule.so from the stick (which must also
#                         hold it) and restart the Launcher, to test the chooser
#                         from a near-clean state (load_chooser_patch)
#   restart_launcher      6 min in: restart the Launcher with unchanged copies
#                         of the libraries a patch would replace bind-mounted
#                         from /tmp, its console output saved to
#                         launcher_console.txt, then end the stale AA session
#                         (restart_test)
#   flash_spapp           at boot: write spapp_patched.img (the stick must hold
#                         it; md5 checked) to the spapp partition, only the
#                         erase blocks that differ, verify, reboot (write_spapp)
#   restore_spapp         the same with spapp_stock.img: back to stock
#   remote_shell          not renamed: while it is on the stick (with a
#                         remote_token file), serve a root shell on the car
#                         hotspot for a PC that sends the token first
#                         (remote_shell_server; client: remote.sh)
# Nothing else persists: a power cycle undoes it.
#
# Insert the stick before power-on: the script then starts ~9 s after boot and
# the capture covers which phone connects first. The clock reads 1970 until
# something sets it, so every stamp also carries seconds since boot.
#
# Output: <stick>/aa_diag_run<N>_<timestamp>/ ; DONE appears when finished. If
# power is cut first, the last line of heartbeat.txt shows how far it got.
# Test on a PC: sh usb/phase1-diag/test_gemn_auto.sh

USB="${0%/*}"
SELF=$0
# Defaults are the display's; test_gemn_auto.sh overrides them to run this
# script against stub SDK tools with a short capture.
SDKBIN="${SDKBIN:-/usr/local/bin}"
CAPTURE_SECONDS="${CAPTURE_SECONDS:-780}"
TICK_SECONDS="${TICK_SECONDS:-10}"
BT_CONNECT_AT_SECONDS="${BT_CONNECT_AT_SECONDS:-150}"
RESTART_AT_SECONDS="${RESTART_AT_SECONDS:-360}"
NET_EVERY_SECONDS=60
# the display's address on its own hotspot (AA tells phones 192.168.0.1:8765)
REMOTE_ADDR="${REMOTE_ADDR:-192.168.0.1}"
REMOTE_PORT="${REMOTE_PORT:-5299}"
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
	bt_states minute
}

# bt_addrs LOG...: the paired phones, i.e. the addresses bluetooth_server
# queries with btSrv_getConnectionState (not its own, logged by
# btSrv_getLocalBtAddr); two hex digits per byte, sorted, unique.
# No awk here or below: busybox 1.29 awk parses "a (x)" as a call to a(),
# which broke run 7, and the PC tests cannot catch such dialect differences.
bt_addrs() {
	grep -h 'btSrv_getConnectionState' "$@" 2>/dev/null |
		sed -n 's/.*pstBtAddr(\([0-9a-f:]*\)).*/:\1:/p' |
		sed 's/:\([0-9a-f]\):/:0\1:/g; s/:\([0-9a-f]\):/:0\1:/g; s/^://; s/:$//' |
		grep -x '[0-9a-f][0-9a-f]\(:[0-9a-f][0-9a-f]\)\{5\}' |
		grep -vx 'ff:ff:ff:ff:ff:ff' | grep -vx '00:00:00:00:00:00' | sort -u
}

# paired_phones: bt_addrs of this run's logcat, discovered on the first call
# and then read from bt_addrs.txt, so addresses from our own queries can never
# feed back into the list
paired_phones() {
	[ -s "$OUT/bt_addrs.txt" ] ||
		bt_addrs "$OUT"/logcat_snapshot.txt "$OUT"/logcat_live.txt > "$OUT/bt_addrs.txt"
	cat "$OUT/bt_addrs.txt"
}

# addr_i32s ADDR: the 6 address bytes as bluetooth_server reads them
# (Parcel::read of 6 bytes, padded to 8), as the two signed decimal i32
# arguments "service call" passes through atoi
addr_i32s() {
	(
		IFS=:
		# shellcheck disable=SC2086 # split the address on ':'
		set -- $1
		echo "$(( (0x$4 >= 128 ? 0x$4 - 256 : 0x$4) * 16777216 + 0x$3 * 65536 + 0x$2 * 256 + 0x$1 )) $(( 0x$6 * 256 + 0x$5 ))"
	)
}

# parcel_word N: word N of a "Result: Parcel(02000000 00000000 '...')" reply
# on stdin (or the multi-line form with "0x00000000: " offsets), in decimal;
# nothing for an error reply. The device prints each 32-bit word as its four
# bytes in memory order, so the value is little-endian (02000000 = 2), not the
# hex 0x02000000 (confirmed live against bluetooth_server).
parcel_word() {
	n=$1
	# shellcheck disable=SC2046 # split the reply into words
	set -- $(sed -n "/Parcel(Error/q; s/.*Parcel(//; s/^ *0x[0-9a-f]*: //; s/'.*//; /^[0-9a-f ]*\$/p")
	[ "$n" -le "$#" ] || return 0
	shift $((n - 1))
	w=$1
	case $w in ????????) ;; *) return 0 ;; esac
	case $w in *[!0-9a-f]*) return 0 ;; esac
	b0=${w%??????}; t=${w#??}; b1=${t%????}; t=${w#????}; b2=${t%??}; b3=${w#??????}
	echo $(( 0x$b0 + 0x$b1 * 256 + 0x$b2 * 65536 + 0x$b3 * 16777216 ))
}

# bounded SECS CMD...: run CMD, killed after SECS where busybox timeout (-t)
# exists (the display), else run CMD directly (PC tests, where the stub
# service replies instantly). A blocked binder call must not stall the collect
# loop (seen live when manual binder calls collided with the minute poll).
bounded() {
	secs=$1
	shift
	if [ "${HAVE_TIMEOUT:-}" = 1 ]; then
		timeout -t "$secs" "$@"
	else
		"$@"
	fi
}
HAVE_TIMEOUT=; timeout -t 1 true >/dev/null 2>&1 && HAVE_TIMEOUT=1

# bt_call CODE ADDR PROFILE: a bluetooth_server binder call taking
# (_BTAddr*, BTProfileType) (BnBlueTooth::onTransact in
# libbluetooth_service.so); prints the first word of the reply
bt_call() {
	(
		# POSIXLY_CORRECT stops the device's getopt from reading a negative
		# address word (e.g. phone A's) as options; bounded caps a blocked call.
		export POSIXLY_CORRECT=1
		# shellcheck disable=SC2046 # addr_i32s prints two words
		set -- "$1" "$2" "$3" $(addr_i32s "$2")
		reply=$(bounded 8 "$SDKBIN"/service call spbluetooth "$1" i32 "$4" i32 "$5" i32 "$3" 2>&1)
		# raw replies, in case the parsing below ever disagrees with the device
		echo "$1 $2 $3: $reply" >> "$OUT/binder_calls.txt"
		echo "$reply" | parcel_word 1
	)
}

# bt_state ADDR PROFILE: btSrv_getConnectionState (0 = disconnected,
# 1 = connecting, 2 = connected); profile 0 = HFP, 2 = A2DP
bt_state() { bt_call 17 "$1" "$2"; }

# bt_connect ADDR PROFILE: btSrv_connect; prints its return code
bt_connect() { bt_call 15 "$1" "$2"; }

# bt_states LABEL: append HFP and A2DP state of every paired phone to
# bt_state.txt
bt_states() {
	{
		echo "=== $1 $(stamp)"
		for a in $(paired_phones); do
			echo "$a hfp=$(bt_state "$a" 0) a2dp=$(bt_state "$a" 2)"
		done
	} >> "$OUT/bt_state.txt" 2>&1
}

# second_phone: from "ADDR STATE" lines on stdin, the first phone that is
# not connected, if exactly one phone is connected (state 2)
second_phone() {
	up=0
	down=
	while read -r addr state; do
		case $state in
		2) up=$((up + 1)) ;;
		'') ;;
		*) [ -n "$down" ] || down=$addr ;;
		esac
	done
	if [ "$up" -eq 1 ] && [ -n "$down" ]; then echo "$down"; fi
}

# aa_session_pids [PROC]: the per-session aa_accessory_service process(es).
# Their cmdline is all NUL bytes ({aa_accessory_se} in ps): pgrep -f sees
# nothing and busybox 1.29 pgrep matches an empty argv[0], so read the
# process name (comm) from /proc instead.
aa_session_pids() {
	for d in "${1:-/proc}"/[0-9]*; do
		{ read -r comm < "$d/comm"; } 2>/dev/null || continue
		case $comm in aa_accessory*) echo "${d##*/}" ;; esac
	done
}

# The two-phone scenario without touching a phone: while one phone runs AA,
# connect the other one with the calls the display's own device list made in
# run 7 (profiles 2, 0, 3; phone B then tried AA) and record whether it comes up. The display's auto-connect stops after the first phone,
# so in run 5 the second phone never connected on its own.
second_phone_test() {
	log=$OUT/second_phone.txt
	echo "second phone test $(stamp)" >> "$log"
	states=$(for a in $(paired_phones); do
		echo "$a $(bt_state "$a" 0)"
	done)
	echo "$states" >> "$log"
	target=$(echo "$states" | second_phone)
	if [ -z "$target" ]; then
		echo "need one connected phone (hfp state 2) and one that is not: skipped" >> "$log"
		return
	fi
	for profile in 2 0 3; do
		echo "connect $target profile $profile $(stamp) ret=$(bt_connect "$target" "$profile")" >> "$log"
	done
	for wait in 5 10 15 30; do
		sleep "$wait"
		echo "$(stamp) $target hfp=$(bt_state "$target" 0)" >> "$log"
	done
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

# wait_until SECONDS CMD...: true as soon as CMD succeeds (checked every
# second), false if it still fails after SECONDS
wait_until() {
	left=$1
	shift
	until "$@"; do
		[ "$left" -gt 0 ] || return 1
		sleep 1
		left=$((left - 1))
	done
}
rm_state_is() { [ "$("$SDKBIN"/getprop init.svc.resourcemanager)" = "$1" ]; }
rm_registered() { "$SDKBIN"/service check ResourceManager | grep -q ': found'; }

# restart_resourcemanager LOG: stop and start init's resourcemanager service,
# between stopping the old Launcher and starting the new one. When a holder
# dies while holding a resource, resourcemanager flags that resource
# "exception" for good (only its constructor clears the flag), and every later
# take() fails. The Launcher, its only client, takes MainScreen at ~9 s after
# boot and Activation when AA starts, so without a fresh resourcemanager the
# new Launcher gets "take activation source fail" (no AA, no phone switch) and
# a black AA screen (runs 1, 5, 7). True once it is registered again.
restart_resourcemanager() {
	wait=${RM_WAIT_SECONDS:-10}
	"$SDKBIN"/setprop ctl.stop resourcemanager
	if ! wait_until "$wait" rm_state_is stopped; then
		echo "resourcemanager did not stop $(stamp)" >> "$1"
		return 1
	fi
	"$SDKBIN"/setprop ctl.start resourcemanager
	if ! wait_until "$wait" rm_state_is running || ! wait_until "$wait" rm_registered; then
		echo "resourcemanager did not come back $(stamp)" >> "$1"
		return 1
	fi
	echo "resourcemanager restarted $(stamp)" >> "$1"
}

# restart_launcher LOG: stop the one Launcher and start a fresh one with its own
# environment and argv (any library bind-mounts must already be in place), keeping
# devicewatcher satisfied with a placeholder and restarting resourcemanager in
# between (restart_resourcemanager), then clear stale aa_accessory
# sessions so phones re-attach to the new Launcher. The new Launcher's console
# goes to launcher_console.txt. Prints the new pid, or nothing if it bailed
# (Launcher left untouched).
restart_launcher() {
	log=$1
	pid=$(pidof Launcher)
	case $pid in
	'' | *' '*)
		echo "need exactly one Launcher, found '$pid': skipped" >> "$log"
		return ;;
	esac
	tr '\0' '\n' < /proc/"$pid"/environ > "$OUT/restart_env.txt"
	tr '\0' '\n' < /proc/"$pid"/cmdline > "$OUT/restart_argv.txt"
	mask=$(proc_umask /proc/"$pid"/status)
	hold=$(hold_launcher_name "$PATCH_DIR" /bin/busybox)
	sleep 1
	if ! pgrep Launcher | grep -qx "$hold"; then
		echo "pgrep Launcher does not list placeholder $hold: skipped, Launcher untouched" >> "$log"
		kill "$hold" 2>/dev/null
		return
	fi
	echo "stopping Launcher $pid $(stamp)" >> "$log"
	if ! stop_pid "$pid" 10; then
		echo "Launcher $pid did not stop: not starting a second one" >> "$log"
		kill "$hold" 2>/dev/null
		return
	fi
	# on failure start the Launcher anyway: if it then dies, devicewatcher
	# reboots the display, which is a clean recovery
	restart_resourcemanager "$log"
	[ -n "$mask" ] && umask "$mask"
	new=$(start_with "$OUT/restart_env.txt" "$OUT/restart_argv.txt" "$OUT/launcher_console.txt")
	echo "started Launcher $new $(stamp)" >> "$log"
	sleep 5
	kill "$hold" 2>/dev/null
	# Run 2: the old session's aa_accessory_service outlives the Launcher and the
	# phone hangs on "connecting". End it so the phone starts a new session that
	# the new Launcher sees from the beginning.
	ps > "$OUT/ps_restart.txt" 2>&1
	for acc in $(aa_session_pids); do
		stop_pid "$acc" 5 && echo "stopped stale aa_accessory_service $acc $(stamp)" >> "$log"
	done
	echo "$new"
}

# The patch loop, once and with unchanged libraries: bind-mount copies over
# PATCH_LIBS, restart the Launcher, and record in restart.txt whether the new
# process mapped the copies (a self-test of the bind-mount + restart harness).
restart_test() {
	log=$OUT/restart.txt
	echo "restart test $(stamp)" >> "$log"
	for lib in $PATCH_LIBS; do
		bind_copy "$lib" "$PATCH_DIR" >> "$log" 2>&1 && echo "bound copy over $lib" >> "$log"
	done
	mount > "$OUT/mount_after_bind.txt" 2>&1
	new=$(restart_launcher "$log")
	[ -n "$new" ] || return
	sleep 20
	bt_states "after restart"
	if kill -0 "$new" 2>/dev/null; then
		cat /proc/"$new"/maps > "$OUT/launcher_maps_restarted_$new.txt"
		echo "Launcher $new alive after 30 s; library mappings (device 00:xx = copy):" >> "$log"
		grep -E 'libandroidautomodule|libhomelauncher' "$OUT/launcher_maps_restarted_$new.txt" \
			| grep ' r-xp ' >> "$log"
	else
		echo "Launcher $new died within 30 s; devicewatcher reboots the display" >> "$log"
	fi
}

# load_chooser_patch: bind-mount the chooser-patched libandroidautomodule.so from
# the stick over the stock one and restart the Launcher so it loads the patch.
# Runs at boot (patch_chooser flag). restart_launcher restarts resourcemanager,
# which is what keeps AA activation (and the phone switch) working after the
# restart. The stick must hold libandroidautomodule.so (the patched copy).
load_chooser_patch() {
	log=$OUT/chooser_patch.txt
	lib=$USB/libandroidautomodule.so
	tgt=/tmp/sp/application/lib/module/libandroidautomodule.so
	echo "load chooser patch $(stamp)" >> "$log"
	if [ ! -f "$lib" ]; then
		echo "no patched lib ($lib) on the stick: skipped" >> "$log"
		return
	fi
	mkdir -p "$PATCH_DIR"
	cp "$lib" "$PATCH_DIR/libandroidautomodule.so"
	if mount -o bind "$PATCH_DIR/libandroidautomodule.so" "$tgt" >> "$log" 2>&1; then
		echo "bound patched lib over $tgt $(stamp)" >> "$log"
	else
		echo "bind-mount failed: skipped" >> "$log"
		return
	fi
	new=$(restart_launcher "$log")
	[ -n "$new" ] || return
	sleep 15
	if kill -0 "$new" 2>/dev/null; then
		cat /proc/"$new"/maps > "$OUT/launcher_maps_chooser_$new.txt"
		echo "Launcher $new up with patch; mapping (device 00:xx = patched copy):" >> "$log"
		grep libandroidautomodule "$OUT/launcher_maps_chooser_$new.txt" | grep ' r-xp ' >> "$log"
	else
		echo "Launcher $new died; devicewatcher reboots the display" >> "$log"
	fi
}

# --- spapp flashing ------------------------------------------------------
# spapp (/application) is squashfs read raw from NAND partition mtd11 (27 MiB,
# 128 KiB erase blocks, no bad blocks seen). /dev/mtdblock11 erases and
# rewrites a whole erase block per write, so changing only the blocks that
# differ keeps the window in which a power cut could leave a block erased to
# the blocks that actually change (one for the chooser patch).
SPAPP_DEV="${SPAPP_DEV:-/dev/mtdblock11}"
SPAPP_BLOCK=131072
SPAPP_STOCK_MD5=c86f4ed48fe6a56cc623543a51eab7c2
SPAPP_PATCHED_MD5=e271c4462fb9cd4c63af6ac8505476e3

# md5_of FILE: its md5 in hex (md5sum on the display, md5 on macOS)
md5_of() {
	if command -v md5sum >/dev/null 2>&1; then
		md5sum < "$1" | cut -d' ' -f1
	else
		md5 -q "$1"
	fi
}

# read_block FILE BS I LEN: LEN bytes of block I. Caches are dropped first
# (where allowed) so a read-back comes from the flash, not the page cache.
read_block() {
	sync
	echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
	dd if="$1" bs="$2" skip="$3" count=1 2>/dev/null | head -c "$4"
}

# write_block IMAGE DEV BS I: copy block I of IMAGE to the same place on DEV
write_block() {
	dd if="$1" of="$2" bs="$3" skip="$4" seek="$4" count=1 conv=notrunc 2>/dev/null
	sync
}

# block_matches IMAGE DEV BS I LEN: block I is the same on both
block_matches() {
	read_block "$2" "$3" "$4" "$5" > "$TMPDIR_SB/dev"
	dd if="$1" bs="$3" skip="$4" count=1 2>/dev/null | cmp -s - "$TMPDIR_SB/dev"
}

# sync_blocks IMAGE DEV BS: make DEV start with IMAGE, rewriting only the
# BS-byte blocks that differ and reading each one back. Prints "block I
# written" per block and a summary; false at the first block that reads back
# wrong. Bytes on DEV past the end of IMAGE are left alone.
sync_blocks() {
	size=$(wc -c < "$1")
	size=$((size))
	blocks=$(((size + $3 - 1) / $3))
	TMPDIR_SB=$(mktemp -d) || return 1
	i=0
	written=0
	while [ "$i" -lt "$blocks" ]; do
		len=$3
		[ $(((i + 1) * $3)) -gt "$size" ] && len=$((size - i * $3))
		if ! block_matches "$1" "$2" "$3" "$i" "$len"; then
			write_block "$1" "$2" "$3" "$i"
			if ! block_matches "$1" "$2" "$3" "$i" "$len"; then
				rm -rf "$TMPDIR_SB"
				echo "block $i verify failed"
				return 1
			fi
			echo "block $i written"
			written=$((written + 1))
		fi
		i=$((i + 1))
	done
	rm -rf "$TMPDIR_SB"
	echo "$written blocks written, $blocks checked"
}

# write_spapp IMAGE MD5 LOG [BS]: if IMAGE has the md5 MD5, sync it onto the
# spapp partition and reboot once every changed block reads back right. A
# placeholder keeps devicewatcher from rebooting mid-write if the Launcher is
# down (it reboots when "pgrep Launcher" finds nothing).
write_spapp() {
	echo "write spapp $1 $(stamp)" >> "$3"
	if [ ! -f "$1" ]; then
		echo "no image $1: skipped" >> "$3"
		return 1
	fi
	sum=$(md5_of "$1")
	if [ "$sum" != "$2" ]; then
		echo "md5 mismatch ($sum, want $2): skipped, nothing written" >> "$3"
		return 1
	fi
	hold=$(hold_launcher_name "$PATCH_DIR" /bin/busybox 2>/dev/null)
	if sync_blocks "$1" "$SPAPP_DEV" "${4:-$SPAPP_BLOCK}" >> "$3" 2>&1; then
		echo "verified, rebooting $(stamp)" >> "$3"
		sync
		reboot
	else
		echo "VERIFY FAILED $(stamp)" >> "$3"
		[ -n "$hold" ] && kill "$hold" 2>/dev/null
		return 1
	fi
}

# read_token FILE: the token in FILE if it is at least 16 hex digits
read_token() {
	t=$({ tr -d ' \r\n' < "$1"; } 2>/dev/null)
	case $t in '' | *[!0-9a-f]*) return 0 ;; esac
	if [ "${#t}" -ge 16 ]; then echo "$t"; fi
}

# remote_gate: one remote-shell connection on stdin/stdout (tcpsvd runs this
# script with --gate). The first line must be REMOTE_TOKEN; the rest runs in
# sh, so a client ends with "exit".
remote_gate() {
	IFS= read -r line
	line=${line%"$(printf '\r')"}
	if [ -n "${REMOTE_TOKEN:-}" ] && [ "$line" = "$REMOTE_TOKEN" ]; then
		exec /bin/sh 2>&1
	fi
	echo denied
}

# A root shell on the car hotspot, for working live from a PC instead of
# blind runs. Only with a valid remote_token on the stick, only on
# REMOTE_ADDR (the hotspot, whose password every paired phone knows, hence the
# token), restarted if tcpsvd dies (e.g. Wi-Fi not up yet), and stopped once
# remote_shell is no longer on the stick (or the stick is gone).
remote_shell_server() {
	log=$OUT/remote.txt
	REMOTE_TOKEN=$(read_token "$USB/remote_token")
	if [ -z "$REMOTE_TOKEN" ]; then
		echo "no remote_token of >= 16 hex digits on the stick: not started" >> "$log"
		return
	fi
	export REMOTE_TOKEN
	srv=
	while [ -e "$USB/remote_shell" ]; do
		if [ -z "$srv" ] || ! kill -0 "$srv" 2>/dev/null; then
			tcpsvd -v -c 2 "$REMOTE_ADDR" "$REMOTE_PORT" /bin/sh "$SELF" --gate >> "$log" 2>&1 &
			srv=$!
			echo "tcpsvd $srv on $REMOTE_ADDR:$REMOTE_PORT $(stamp)" >> "$log"
		fi
		sleep "$TICK_SECONDS"
	done
	[ -n "$srv" ] && kill "$srv" 2>/dev/null
	echo "remote_shell left the stick: stopped $(stamp)" >> "$log"
}

collect() {
	echo "started $(stamp)" > "$OUT/STARTED"
	[ -e "$USB/remote_shell" ] && remote_shell_server &
	# flash first, before anything else uses the partition; both reboot when done
	take_flag "$USB/restore_spapp" && write_spapp "$USB/spapp_stock.img" "$SPAPP_STOCK_MD5" "$OUT/spapp.txt"
	take_flag "$USB/flash_spapp" && write_spapp "$USB/spapp_patched.img" "$SPAPP_PATCHED_MD5" "$OUT/spapp.txt"
	# load the chooser patch as early as possible (before AA settles)
	take_flag "$USB/patch_chooser" && load_chooser_patch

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
		if [ "$elapsed" -eq "$BT_CONNECT_AT_SECONDS" ] && take_flag "$USB/connect_second_phone"; then
			second_phone_test &
		fi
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

# tcpsvd runs this script with --gate for each remote-shell connection
if [ "${1:-}" = --gate ]; then
	remote_gate
	exit 0
fi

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
