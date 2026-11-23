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
# args_of_has PID TEXT: the process's arguments contain TEXT (/proc on Linux,
# ps on macOS; busybox ps has no -p)
args_of_has() {
	if [ -r "/proc/$1/cmdline" ]; then
		tr '\0' ' ' < "/proc/$1/cmdline" | grep -q -- "$2"
	else
		ps -o args= -p "$1" | grep -q -- "$2"
	fi
}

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

# load_chooser_patch: binds the patched lib from the stick, then restart_launcher
# bails here (no pidof/Launcher on a PC), so we check the bind step only.
mkdir -p "$U/lcp_usb" "$U/lcp_out"
echo "patched" > "$U/lcp_usb/libandroidautomodule.so"
# shellcheck disable=SC2030,SC2034 # USB/OUT/PATCH_DIR read by sourced load_chooser_patch
(
	USB=$U/lcp_usb; OUT=$U/lcp_out; PATCH_DIR=$U/lcp_patch
	mount() { echo "$*" >> "$U/lcp.mount"; }
	load_chooser_patch
)
tgt=/tmp/sp/application/lib/module/libandroidautomodule.so
check "load_chooser_patch: copies the patched lib to the patch dir" \
	cmp -s "$U/lcp_usb/libandroidautomodule.so" "$U/lcp_patch/libandroidautomodule.so"
check "load_chooser_patch: bind-mounts the patched lib over the stock one" \
	test "$(cat "$U/lcp.mount" 2>/dev/null)" = "-o bind $U/lcp_patch/libandroidautomodule.so $tgt"
check "load_chooser_patch: logs that it bound the patch" grep -q 'bound patched lib' "$U/lcp_out/chooser_patch.txt"
# shellcheck disable=SC2030,SC2034 # USB/OUT read by sourced load_chooser_patch
(
	USB=$U/empty_usb; OUT=$U/lcp_out2
	mkdir -p "$U/empty_usb" "$U/lcp_out2"
	mount() { echo "SHOULD-NOT-RUN" >> "$U/lcp.mount2"; }
	load_chooser_patch
)
check "load_chooser_patch: skips with no patched lib on the stick" \
	grep -q 'no patched lib' "$U/lcp_out2/chooser_patch.txt"
check "load_chooser_patch: does not bind-mount when skipping" test ! -e "$U/lcp.mount2"

# bluetooth_server, driven through "service call spbluetooth" (binder)
cat > "$U/btlog" <<'EOF'
01-01 00:00:09.219 D/BlueToothImpl(  703): [btSrv_getConnectionState:1012] pstBtAddr(02:11:22:d3:44:55) eProfile=0 State=2.
01-01 00:00:09.219 D/BlueToothImpl(  703): [btSrv_getConnectionState:1012] pstBtAddr(02:66:77:08:99:aa) eProfile=0 State=0.
01-01 00:00:09.219 D/BlueToothImpl(  703): [btSrv_getDenyConnection:1063] pstBtAddr(ff:ff:ff:ff:ff:ff) profiles=0.
01-01 00:00:09.839 D/BlueToothImpl(  703): [btSrv_getConnectionState:1012] pstBtAddr(0:0:0:0:0:0) eProfile=2 State=0.
01-01 00:00:09.849 D/BlueToothImpl(  703): [btSrv_connect:907] pstBtAddr(a:b:c:d:e:f) eProfile=0
01-01 00:00:09.869 D/BlueToothImpl(  703): [btSrv_getConnectionState:1012] pstBtAddr(02:11:22:d3:44:55) eProfile=2 State=2.
01-01 00:00:09.879 D/BlueToothImpl(  703): [btSrv_getLocalBtAddr:770] pstBtAddr(02:00:00:00:00:01), size=6
01-01 00:00:09.889 D/BlueToothImpl(  703): [btSrv_getConnectionState:1012] pstBtAddr(a:b:c:d:e:f) eProfile=0 State=0.
EOF
printf '02:11:22:d3:44:55\n02:66:77:08:99:aa\n0a:0b:0c:0d:0e:0f\n' > "$U/addrs.expected"
bt_addrs "$U/btlog" > "$U/addrs"
check "bt_addrs: paired addresses (not the local one), padded, sorted, unique" cmp -s "$U/addrs.expected" "$U/addrs"
check "addr_i32s: little-endian, signed like atoi wants" \
	test "$(addr_i32s 02:11:22:d3:44:55)" = "-752742142 21828"
check "addr_i32s: small bytes" test "$(addr_i32s 01:02:03:04:05:06)" = "67305985 1541"

check "parcel_word: little-endian (device prints 02000000 for value 2)" \
	test "$(echo "Result: Parcel(02000000 00000000   '........')" | parcel_word 1)" = 2
check "parcel_word: little-endian second word" \
	test "$(echo "Result: Parcel(02000000 0f000000   '........')" | parcel_word 2)" = 15
check "parcel_word: little-endian multi-byte value" \
	test "$(echo "Result: Parcel(e0010000   '....')" | parcel_word 1)" = 480
printf "Result: Parcel(\n  0x00000000: 02000000 00000000 '........')\n" > "$U/multiline"
check "parcel_word: multi-line reply with offsets" test "$(parcel_word 1 < "$U/multiline")" = 2
check "parcel_word: nothing for an error reply" \
	test -z "$(echo 'Result: Parcel(Error: 0xffffffb6 "Not a data message")' | parcel_word 1)"

mkdir -p "$U/sdk" "$U/out"
cat > "$U/sdk/service" <<EOF
#!/bin/sh
# the device runs every arg through getopt, so a negative i32 looks like
# options unless POSIXLY_CORRECT stops option scanning at "call"
if [ -z "\$POSIXLY_CORRECT" ]; then
	for a in "\$@"; do case \$a in -[0-9]*) echo "service: invalid option"; exit 1 ;; esac; done
fi
echo "\$*" >> "$U/service.args"
case "\$3" in
17) echo "Result: Parcel(02000000 00000000   '........')" ;;
15) echo "Result: Parcel(00000000   '....')" ;;
esac
EOF
chmod +x "$U/sdk/service"
# shellcheck disable=SC2034 # read by the sourced functions
SDKBIN=$U/sdk
OUT=$U/out
cp "$U/btlog" "$OUT/logcat_snapshot.txt"
paired_phones > "$U/addrs.first"
check "paired_phones: discovered from the logs" cmp -s "$U/addrs.expected" "$U/addrs.first"
check "paired_phones: saved to bt_addrs.txt" cmp -s "$U/addrs.expected" "$OUT/bt_addrs.txt"
echo "x [btSrv_getConnectionState:1012] pstBtAddr(12:34:56:78:9a:bc) eProfile=0 State=0." >> "$OUT/logcat_snapshot.txt"
paired_phones > "$U/addrs.again"
check "paired_phones: cached after the first call" cmp -s "$U/addrs.expected" "$U/addrs.again"
check "bt_state: prints the state from the reply" test "$(bt_state 01:02:03:04:05:06 2)" = 2
check "bt_state: calls getConnectionState (17) with the encoded address" \
	test "$(tail -n 1 "$U/service.args")" = "call spbluetooth 17 i32 67305985 i32 1541 i32 2"
# 02:11:22:d3... encodes to a negative first i32; only the POSIXLY_CORRECT fix lets it through
check "bt_state: works for an address whose i32 is negative" test "$(bt_state 02:11:22:d3:44:55 0)" = 2
# a blocked binder call must not hang forever where busybox timeout exists
# (the display); on a PC without timeout this is a no-op and is skipped
if [ "${HAVE_TIMEOUT:-}" = 1 ]; then
	printf '#!/bin/sh\nsleep 600\n' > "$U/hang"; chmod +x "$U/hang"
	t0=$(date +%s); HAVE_TIMEOUT=1 bounded 2 "$U/hang" >/dev/null 2>&1; t1=$(date +%s)
	check "bounded: kills a hung binder call (does not stall the loop)" test $((t1 - t0)) -lt 20
else
	echo "SKIP  bounded timeout (no busybox timeout here; run usb/test_busybox.sh)"
fi
check "bt_connect: prints the return code" test "$(bt_connect 01:02:03:04:05:06 0)" = 0
check "bt_connect: calls connect (15) with the encoded address" \
	test "$(tail -n 1 "$U/service.args")" = "call spbluetooth 15 i32 67305985 i32 1541 i32 0"
check "bt_call: keeps the raw reply in binder_calls.txt" \
	grep -q "^15 01:02:03:04:05:06 0: Result: Parcel(00000000" "$OUT/binder_calls.txt"

check "second_phone: the paired phone that is not connected" \
	test "$(printf 'aa 2\nbb 0\n' | second_phone)" = bb
check "second_phone: nothing when both are connected" test -z "$(printf 'aa 2\nbb 2\n' | second_phone)"
check "second_phone: nothing when none is connected" test -z "$(printf 'aa 0\nbb 0\n' | second_phone)"
check "second_phone: nothing when states are unknown" test -z "$(printf 'aa \nbb \n' | second_phone)"

# On the display the session process's cmdline is all NUL bytes (ps shows
# {aa_accessory_se}), so only its comm identifies it
mkdir -p "$U/proc/123" "$U/proc/124" "$U/proc/125"
echo "aa_accessory_se" > "$U/proc/123/comm"
printf '\0\0\0\0' > "$U/proc/123/cmdline"
echo "aa_manager_serv" > "$U/proc/124/comm"
echo "sh" > "$U/proc/125/comm"
check "aa_session_pids: finds the session process by its comm" test "$(aa_session_pids "$U/proc")" = 123

# restart_resourcemanager, against a stub init: setprop ctl.stop/ctl.start set
# the service state that getprop init.svc.* and service check report. STUCK
# names a state the service never leaves (a ctl message init ignored).
mkdir -p "$U/rmsdk"
cat > "$U/rmsdk/setprop" <<EOF
#!/bin/sh
echo "\$*" >> "$U/rm.setprop"
[ "\$(cat "$U/rm.state")" = "\$STUCK" ] && exit 0
case \$1 in
ctl.stop) echo stopped > "$U/rm.state" ;;
ctl.start) echo running > "$U/rm.state" ;;
esac
EOF
cat > "$U/rmsdk/getprop" <<EOF
#!/bin/sh
[ "\$1" = init.svc.resourcemanager ] && cat "$U/rm.state"
EOF
cat > "$U/rmsdk/service" <<EOF
#!/bin/sh
if [ "\$*" = "check ResourceManager" ] && [ "\$(cat "$U/rm.state")" = running ]; then
	echo "Service ResourceManager: found"
else
	echo "Service \$2: not found"
fi
EOF
chmod +x "$U/rmsdk/setprop" "$U/rmsdk/getprop" "$U/rmsdk/service"
# rm_restart LOG [STUCK]: restart_resourcemanager with the stub, 2 s per wait
rm_restart() {
	echo running > "$U/rm.state"
	: > "$U/rm.setprop"
	# exported, not VAR=x prefixes: busybox ash does not pass a prefix on a
	# function call to the commands the function runs
	(export SDKBIN="$U/rmsdk" STUCK="${2:-}" RM_WAIT_SECONDS=2; restart_resourcemanager "$1")
}
check "restart_resourcemanager: true when it comes back" rm_restart "$U/rm.log"
check "restart_resourcemanager: stops, then starts the init service" \
	test "$(cat "$U/rm.setprop")" = "ctl.stop resourcemanager
ctl.start resourcemanager"
check "restart_resourcemanager: leaves it running" test "$(cat "$U/rm.state")" = running
check "restart_resourcemanager: logs the restart" grep -q 'resourcemanager restarted' "$U/rm.log"
check "restart_resourcemanager: false when it does not stop" not rm_restart "$U/rm.log2" running
check "restart_resourcemanager: does not start it again when it did not stop" \
	not grep -q ctl.start "$U/rm.setprop"
check "restart_resourcemanager: logs that it did not stop" grep -q 'did not stop' "$U/rm.log2"
check "restart_resourcemanager: false when it does not come back" not rm_restart "$U/rm.log3" stopped
check "restart_resourcemanager: logs that it did not come back" grep -q 'did not come back' "$U/rm.log3"

# remote shell: token file and the per-connection gate
printf '0123456789abcdef0123456789abcdef\n' > "$U/token"
check "read_token: a hex token of 32 digits" test "$(read_token "$U/token")" = 0123456789abcdef0123456789abcdef
printf 'abc123\n' > "$U/shorttoken"
check "read_token: nothing for fewer than 16 hex digits" test -z "$(read_token "$U/shorttoken")"
printf 'not a token at all!\n' > "$U/badtoken"
check "read_token: nothing for non-hex text" test -z "$(read_token "$U/badtoken")"
check "read_token: nothing for a missing file" test -z "$(read_token "$U/none")"
# shellcheck disable=SC2034 # REMOTE_TOKEN is read by remote_gate
gate() { (REMOTE_TOKEN=$1; shift; printf '%s\n' "$@" | remote_gate) 2>&1; }
check "remote_gate: runs the commands after the right token" \
	test "$(gate s3cr3t0123456789 s3cr3t0123456789 'echo remote-ok' exit)" = remote-ok
gate s3cr3t0123456789 wrongtoken0123456 "touch $U/pwned" exit > "$U/gate.out"
check "remote_gate: refuses a wrong token" grep -qx denied "$U/gate.out"
check "remote_gate: runs nothing after a wrong token" test ! -e "$U/pwned"
gate '' '' "touch $U/pwned" exit > /dev/null
check "remote_gate: refuses everything without a token" test ! -e "$U/pwned"

# sync_blocks: a 4-block "partition" (plain file) with 16-byte blocks and an
# image of 3.5 blocks; bytes past the image's end must stay untouched
printf 'AAAAAAAAAAAAAAAABBBBBBBBBBBBBBBBCCCCCCCCCCCCCCCCDDDDDDDD' > "$U/img"
printf 'AAAAAAAAAAAAAAAABBBBBBBBBBBBBBBBCCCCCCCCCCCCCCCCDDDDDDDDtailtail' > "$U/same"
printf 'AAAAAAAAAAAAAAAAbBBBBBBBBBBBBBBBCCCCCCCCCCCCCCCCDDDDDDDxtailtail' > "$U/dev"
cp "$U/same" "$U/same.orig"
sync_blocks "$U/img" "$U/same" 16 > "$U/sb.same"; rc=$?
check "sync_blocks: true for a partition that already matches" test "$rc" = 0
check "sync_blocks: writes nothing when it matches" grep -q '^0 blocks written' "$U/sb.same"
check "sync_blocks: leaves a matching partition as it was" cmp -s "$U/same" "$U/same.orig"
sync_blocks "$U/img" "$U/dev" 16 > "$U/sb.dev"; rc=$?
check "sync_blocks: true after rewriting changed blocks" test "$rc" = 0
check "sync_blocks: rewrites exactly the changed blocks (1 and the short last one)" \
	test "$(grep -c '^block' "$U/sb.dev")" = 2 -a "$(grep '^block' "$U/sb.dev" | cut -d' ' -f2 | tr '\n' ' ')" = "1 3 "
check "sync_blocks: the partition then starts with the image, bytes after it untouched" \
	cmp -s "$U/same.orig" "$U/dev"
# a write that does not reach the flash must be caught by the read-back
cp "$U/same.orig" "$U/dev2"
printf 'X' | dd of="$U/dev2" bs=1 seek=20 conv=notrunc 2>/dev/null
(
	write_block() { :; }
	sync_blocks "$U/img" "$U/dev2" 16
) > "$U/sb.fail"; rc=$?
check "sync_blocks: false when a block reads back wrong" test "$rc" != 0
check "sync_blocks: says which block failed" test "$(tail -n 1 "$U/sb.fail")" = "block 1 verify failed"

# write_spapp: only an image with the expected md5 is written, then reboot
cp "$U/same.orig" "$U/dev3"
good=$(md5_of "$U/img")
# shellcheck disable=SC2030,SC2034 # SPAPP_DEV is read by write_spapp
(
	SPAPP_DEV=$U/dev3
	reboot() { echo rebooted >> "$U/ws.reboot"; }
	write_spapp "$U/img" 0123456789abcdef0123456789abcdef "$U/ws.log" 16
)
check "write_spapp: refuses an image whose md5 does not match" grep -q 'md5 mismatch' "$U/ws.log"
check "write_spapp: does not touch the partition then" cmp -s "$U/dev3" "$U/same.orig"
check "write_spapp: does not reboot then" test ! -e "$U/ws.reboot"
printf 'Z' | dd of="$U/dev3" bs=1 seek=40 conv=notrunc 2>/dev/null
# shellcheck disable=SC2031,SC2034
(
	SPAPP_DEV=$U/dev3
	reboot() { echo rebooted >> "$U/ws.reboot"; }
	write_spapp "$U/img" "$good" "$U/ws.log2" 16
)
check "write_spapp: writes an image with the right md5" cmp -s "$U/dev3" "$U/same.orig"
check "write_spapp: logs the verified write" grep -q '1 blocks written' "$U/ws.log2"
check "write_spapp: reboots after a verified write" grep -q rebooted "$U/ws.reboot"
check "write_spapp: refuses a missing image" not write_spapp "$U/none.img" "$good" "$U/ws.log3" 16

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
# opt in to connecting the second phone
: > "$STICK/connect_second_phone"
# opt in to the remote shell (served on 127.0.0.1 here, 192.168.0.1 in the car)
TOKEN=fedcba9876543210fedcba9876543210
[ "${RUN_REMOTE_NET:-}" = 1 ] && : > "$STICK/remote_shell"
echo "$TOKEN" > "$STICK/remote_token"
echo "$TOKEN" > "$WORK/token.mac"
RPORT=$((20000 + $$ % 20000))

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
stub logcat 'if [ "$1" = -d ]; then echo "stub logcat snapshot"
echo "D/BlueToothImpl(  703): [btSrv_getConnectionState:1012] pstBtAddr(02:11:22:d3:44:55) eProfile=0 State=2."
echo "D/BlueToothImpl(  703): [btSrv_getConnectionState:1012] pstBtAddr(02:66:77:08:99:aa) eProfile=0 State=0."
else
echo $$ > '"$WORK"'/logcat.pid; echo "stub logcat live"; exec sleep 600; fi'
stub getprop 'echo "[init.svc.ncLauncher]: [running]"'
# the phone 02:11:22:... (first i32 -752742142) is connected, 02:66:77:... is not
# shellcheck disable=SC2016 # stub bodies are literal shell, expanded by the stub
stub service 'case "$1 $3" in
"list "*) echo "Found 1 services:" ;;
"call 17") echo "$*" >> '"$WORK"'/service.calls
  case "$5" in -752742142) s=2 ;; *) s=0 ;; esac
  echo "Result: Parcel(0${s}000000 00000000   '"'"'........'"'"')" ;;
"call 15") echo "$*" >> '"$WORK"'/service.calls
  echo "Result: Parcel(00000000   '"'"'....'"'"')" ;;
esac'
stub hostapd_cli 'echo "stub station $*"'

env -i HOME=/ PATH=/sbin:/bin:/usr/sbin:/usr/bin ACTION=add DEVTYPE=partition \
	SDKBIN="$SDK" CAPTURE_SECONDS=2 TICK_SECONDS=1 RESTART_AT_SECONDS=0 BT_CONNECT_AT_SECONDS=0 \
	REMOTE_ADDR=127.0.0.1 REMOTE_PORT=$RPORT \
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
has_text() { case $1 in *"$2"*) return 0 ;; esac; return 1; }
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
check "Bluetooth state of each paired phone polled" has bt_state.txt '^02:11:22:d3:44:55 hfp=2 a2dp=2'
check "Bluetooth state includes the other phone" has bt_state.txt '^02:66:77:08:99:aa hfp=0 a2dp=0'
check "second phone flag consumed" \
	test -e "$STICK/connect_second_phone.done" -a ! -e "$STICK/connect_second_phone"
check "second phone test picks the disconnected phone" has second_phone.txt '^connect 02:66:77:08:99:aa'
# the profile order the display's own device list used in run 7 (A2DP, HFP, 3)
check "second phone connected like the device list does (profiles 2, 0, 3)" \
	test "$(grep ' 15 i32 142042626 i32 43673 ' "$WORK/service.calls" | sed 's/.* //' | tr '\n' ' ')" = "2 0 3 "
check "getprop captured at the end" has getprop_end.txt 'init.svc.ncLauncher'
check "restart flag consumed" test -e "$STICK/restart_launcher.done" -a ! -e "$STICK/restart_launcher"
check "restart test skipped without a Launcher" has restart.txt 'skipped'

# The token/gate LOGIC is unit-tested above (read_token, remote_gate) in every
# shell. This block is the live tcpsvd+nc round trip; it needs busybox tcpsvd
# and is opt-in (RUN_REMOTE_NET=1) because loopback inside a podman container is
# slow/flaky. The remote shell was also validated on the real display.
if [ "${RUN_REMOTE_NET:-}" = 1 ] && command -v tcpsvd >/dev/null 2>&1 && command -v nc >/dev/null 2>&1; then
	remote() { REMOTE_ADDR=127.0.0.1 REMOTE_PORT=$RPORT REMOTE_TOKEN_FILE=$1 sh "$HERE/remote.sh" "$2" 2>&1; }
	check "remote shell: runs a command for the client with the token" \
		test "$(remote "$WORK/token.mac" 'echo remote-ok')" = remote-ok
	# shellcheck disable=SC2016 # $LD_LIBRARY_PATH is for the remote shell
	check "remote shell: has the display's environment (LD_LIBRARY_PATH)" \
		has_text "$(remote "$WORK/token.mac" 'echo $LD_LIBRARY_PATH')" /usr/local/lib
	echo 00000000000000000000000000000000 > "$WORK/token.wrong"
	check "remote shell: refuses a wrong token" test "$(remote "$WORK/token.wrong" 'echo remote-ok')" = denied
	check "remote shell: logs connections" has remote.txt 'tcpsvd'
	rm "$STICK/remote_shell"
	sleep 3
	check "remote shell: stops once remote_shell leaves the stick" \
		test -z "$(remote "$WORK/token.mac" 'echo remote-ok')"
else
	echo "SKIP  remote shell live round-trip (opt in with RUN_REMOTE_NET=1)"
fi

if [ $fail -ne 0 ] && [ -n "$OUT" ]; then
	echo "--- output of the failed run ($OUT)"
	head -n 3 "$OUT"/*
fi
finished=1
exit $fail
