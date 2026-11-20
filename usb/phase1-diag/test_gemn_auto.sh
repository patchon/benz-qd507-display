#!/bin/sh
# Tests for gemn_auto.sh, runnable on any PC (macOS or Linux).
#
# Unit tests source the script's functions (GEMN_LIB=1) and run them against
# temporary files and processes. The end-to-end test runs the whole script in
# a bare environment like the one mdev gives it on the display, against stub
# SDK tools that fail the way the display's real binaries did in run 1 when the
# dynamic loader cannot find liblog.so in /usr/local/lib.
#
# usage: sh usb/phase1-diag/test_gemn_auto.sh     (exit status 0 = all pass)

# The helpers below are called through check "$@", which shellcheck cannot see.
# shellcheck disable=SC2329

set -u
HERE=$(cd "${0%/*}" && pwd)
WORK=$(mktemp -d)
finished=0
# a sourced script that exits would end this test early with status 0
on_exit() {
	rc=$?
	[ "$finished" = 1 ] || { echo "FAIL  test ended early"; rc=1; }
	pkill -f "$WORK/" 2>/dev/null
	rm -rf "$WORK"
	exit "$rc"
}
trap on_exit EXIT

fail=0
check() { # check NAME COMMAND...
	name=$1
	shift
	if "$@"; then echo "PASS  $name"; else echo "FAIL  $name"; fail=1; fi
}
not() { ! "$@"; }
# wait_for FILE: up to 5 s for FILE to become non-empty
wait_for() {
	n=0
	while [ ! -s "$1" ] && [ $n -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
}
# spawn COMMAND...: start it detached (init reaps it) and print its pid
spawn() { ( "$@" </dev/null >/dev/null 2>&1 & echo $! ); }
no_home() { [ -s "$1" ] && ! grep -q '^HOME=' "$1"; }
args_of_has() { ps -o args= -p "$1" | grep -q -- "$2"; }

# --- unit tests: functions of gemn_auto.sh -----------------------------------
# shellcheck disable=SC2034 # read by gemn_auto.sh: define functions, run nothing
GEMN_LIB=1
# not followed: shellcheck would take the script's final exit for this file's
# shellcheck source=/dev/null
. "$HERE/gemn_auto.sh"
U=$WORK/unit
mkdir -p "$U"

: > "$U/flag"
check "take_flag: true when the flag file exists" take_flag "$U/flag"
check "take_flag: renames it to .done" test -e "$U/flag.done" -a ! -e "$U/flag"
check "take_flag: false the next time" not take_flag "$U/flag"

printf 'Name:\tLauncher\nUmask:\t0022\nState:\tS (sleeping)\n' > "$U/status"
check "proc_umask: reads the Umask field" test "$(proc_umask "$U/status")" = 0022

cat > "$U/prog" <<'EOF'
#!/bin/sh
env > "$RECORD.env"
for a in "$@"; do echo "$a"; done > "$RECORD.args"
echo "to the log"
echo $$ > "$RECORD.pid"
EOF
chmod +x "$U/prog"
printf 'PATH=/usr/bin:/bin\nRECORD=%s\nSPACED=a b\n' "$U/rec" > "$U/env"
printf '%s\n--dfb:no-layers-clear\narg with space\n' "$U/prog" > "$U/argv"
printf -- '--dfb:no-layers-clear\narg with space\n' > "$U/args.expected"
pid=$(start_with "$U/env" "$U/argv" "$U/log")
wait_for "$U/rec.pid"
check "start_with: prints the pid of the started program" \
	test -n "$pid" -a "$pid" = "$(cat "$U/rec.pid" 2>/dev/null)"
check "start_with: passes the saved environment" grep -qx 'SPACED=a b' "$U/rec.env"
check "start_with: passes no other environment" no_home "$U/rec.env"
check "start_with: passes the saved arguments" cmp -s "$U/args.expected" "$U/rec.args"
check "start_with: sends output to the log" grep -q 'to the log' "$U/log"

p=$(spawn sleep 60)
check "stop_pid: stops a process with SIGTERM" stop_pid "$p" 3
p=$(spawn sh -c 'trap "" TERM; while :; do sleep 1; done')
check "stop_pid: falls back to SIGKILL" stop_pid "$p" 1

mount() { echo "$*" > "$U/mount.args"; }
mkdir -p "$U/app"
echo "library" > "$U/app/libx.so"
check "bind_copy: succeeds" bind_copy "$U/app/libx.so" "$U/patch"
check "bind_copy: copies the library" cmp -s "$U/app/libx.so" "$U/patch/libx.so"
check "bind_copy: binds the copy over the original" \
	test "$(cat "$U/mount.args" 2>/dev/null)" = "-o bind $U/patch/libx.so $U/app/libx.so"
unset -f mount

mkdir -p "$U/sdk" "$U/out"
printf '#!/bin/sh\necho "stub aacmd $*"\n' > "$U/sdk/aacmd"
chmod +x "$U/sdk/aacmd"
# shellcheck disable=SC2034 # read by the sourced functions
SDKBIN=$U/sdk
OUT=$U/out
aa_devices "before restart"
check "aa_devices: labels the snapshot" grep -q '^=== before restart uptime=' "$U/out/aa_devices.txt"
check "aa_devices: records aacmd --getDeviceList" grep -qx 'stub aacmd --getDeviceList' "$U/out/aa_devices.txt"
stop_aa_session "$U/out/stop.log"
check "stop_aa_session: runs aacmd --AAstop" grep -qx 'stub aacmd --AAstop' "$U/out/stop.log"

h=$(hold_launcher_name "$U/hold" "$(command -v sleep)")
sleep 1
check "hold_launcher_name: runs with Launcher in argv[0]" args_of_has "$h" '/Launcher/sleep 600'
kill "$h" 2>/dev/null

# --- end-to-end: the whole script as mdev runs it ----------------------------
STICK=$WORK/stick
SDK=$WORK/sdkbin
mkdir -p "$STICK" "$SDK"
cp "$HERE/gemn_auto.sh" "$STICK/"
# an earlier run at the same 1970 boot time must not be written into
OLD=$STICK/aa_diag_run1_19700101_000009
mkdir "$OLD"
# opt in to the restart test; with no Launcher on this PC it must skip
: > "$STICK/restart_launcher"

# stub NAME BODY: an SDK tool that only runs if /usr/local/lib is searched
stub() {
	cat > "$SDK/$1" <<EOF
#!/bin/sh
case ":\${LD_LIBRARY_PATH-}:" in
*:/usr/local/lib:*) ;;
*) echo "\$0: error while loading shared libraries: liblog.so: cannot open shared object file: No such file or directory" >&2
   exit 127 ;;
esac
$2
EOF
	chmod +x "$SDK/$1"
}
# shellcheck disable=SC2016 # stub bodies are literal shell, expanded by the stub
stub logcat 'if [ "$1" = -d ]; then echo "stub logcat snapshot"; else
echo $$ > '"$WORK"'/logcat.pid; echo "stub logcat live"; exec sleep 600; fi'
stub getprop 'echo "[init.svc.ncLauncher]: [running]"'
stub service 'echo "Found 1 services:"'
stub hostapd_cli 'echo "stub station $*"'
stub aacmd 'echo "stub aacmd $*"'

env -i HOME=/ PATH=/sbin:/bin:/usr/sbin:/usr/bin ACTION=add DEVTYPE=partition \
	SDKBIN="$SDK" CAPTURE_SECONDS=2 TICK_SECONDS=1 RESTART_AT_SECONDS=0 \
	"$STICK/gemn_auto.sh"
started_rc=$?
done_at_return=$(ls "$STICK"/aa_diag_*/DONE 2>/dev/null)

i=0
while [ $i -lt 15 ] && ! ls "$STICK"/aa_diag_*/DONE >/dev/null 2>&1; do
	sleep 1
	i=$((i + 1))
done
OUT=
for d in "$STICK"/aa_diag_*; do [ "$d" != "$OLD" ] && [ -d "$d" ] && OUT=$d; done

has() { grep -q -- "$2" "$OUT/$1" 2>/dev/null; }
logcat_stopped() { ! kill -0 "$(cat "$WORK/logcat.pid" 2>/dev/null)" 2>/dev/null; }
named_run2() { case ${OUT##*/} in aa_diag_run2_*) return 0 ;; esac; return 1; }
lines_at_least() { [ "$(wc -l 2>/dev/null < "$OUT/$1" || echo 0)" -ge "$2" ]; }
# the display's clock reads 1970, so stamps carry seconds since boot; this
# machine may have no /proc/uptime, then only the field itself is checked
if [ -r /proc/uptime ]; then UPTIME='uptime=[0-9]'; else UPTIME='uptime='; fi

check "returns to mdev at once (exit 0)" test "$started_rc" -eq 0 -a -z "$done_at_return"
check "capture finishes (DONE)" test -f "$OUT/DONE"
check "new run gets the next number" named_run2
check "earlier run left untouched" test ! -e "$OLD/STARTED"
check "logcat snapshot captured" has logcat_snapshot.txt 'stub logcat snapshot'
check "live logcat captured" has logcat_live.txt 'stub logcat live'
check "live logcat stopped at the end" logcat_stopped
check "getprop captured" has getprop.txt 'init.svc.ncLauncher'
check "service list captured" has service_list.txt 'Found 1 services'
check "STARTED records uptime" has STARTED "$UPTIME"
check "DONE records uptime" has DONE "$UPTIME"
check "heartbeat line every tick" lines_at_least heartbeat.txt 2
check "heartbeat records uptime" has heartbeat.txt "$UPTIME"
check "Wi-Fi stations captured" has net_live.txt 'stub station -i wlan0 all_sta'
check "Wi-Fi snapshot stamped" has net_live.txt "=== $UPTIME"
check "kernel log snapshot stamped" has dmesg_live.txt "=== $UPTIME"
check "AA device list captured" has aa_devices.txt 'stub aacmd --getDeviceList'
check "getprop captured at the end" has getprop_end.txt 'init.svc.ncLauncher'
check "restart flag consumed" test -e "$STICK/restart_launcher.done" -a ! -e "$STICK/restart_launcher"
check "restart test skipped without a Launcher" has restart.txt 'skipped'

if [ $fail -ne 0 ] && [ -n "$OUT" ]; then
	echo "--- output of the failed run ($OUT)"
	head -n 3 "$OUT"/*
fi
finished=1
exit $fail
