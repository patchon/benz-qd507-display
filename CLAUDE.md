# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this directory is

Not a source tree. It holds a vendor firmware release for an automotive display
(QD507, Mercedes-Benz in-cell panel, "S7" variant, QA build, 2026-02-05, v2.0.65),
originally shipped as `QD507-Benz-incell-S7-QA-2026.02.05-v2.0.65.zip`. There is
nothing to build. Work here is firmware analysis and patching: unpacking and
inspecting the images, and USB scripts that run on the display. Each USB script
has a `test_*.sh` next to it (e.g. `usb/phase1-diag/test_gemn_auto.sh`: unit tests
plus a run in a bare mdev-like environment against stub SDK tools).
- **The gate before a stick goes to the car:** `sh usb/test_busybox.sh`. It runs
  every test inside `busybox:1.29.3` (podman or docker), the display's exact
  BusyBox, because macOS awk/sed/ps differ (run 7 broke on a BusyBox awk quirk).
- Also: `sh <test>` and `dash <test>` on the PC, and `shellcheck -s sh`.
- Avoid awk in device scripts; the `service` tool needs `POSIXLY_CORRECT=1` for
  negative i32 args, and its reply words are little-endian.
- The remote-shell live round trip is opt-in (`RUN_REMOTE_NET=1`): loopback in a
  podman container is flaky, and the token/gate logic is unit-tested without it.

The git repo holds only our own work (`CLAUDE.md`, `tools/`, `usb/`). The two
`.BIN` images and `extracted/` are gitignored: on a fresh clone, copy
`GEMINI_PACK.BIN` and `ISPBOOOT.BIN` from the zip into the repo root and rerun
the extraction steps below. Treat the `.BIN` files as read-only originals and
never write derived output over them.

The name `GEMINI_PACK.BIN` refers to the vendor's "Gemini" ISP package format. It
has nothing to do with the Gemini CLI.

## The two images

The platform is a Sunplus SoC (strings say "update by Sunplus SDK") running ARM
Linux (armhf userspace, GCC 9.2 Arm toolchain) with a Qt launcher app.

**`ISPBOOOT.BIN`** (~89 MB): full Sunplus ISP (in-system programming) image for
USB, SD card or UART flashing.
- Starts with magic `XBUT` (xBoot, built Apr 17 2023), followed by U-Boot and
  embedded U-Boot ISP scripts (`setenv isp_*`, `ispsp progress`, `mmc write`,
  `nand write`). You can read the scripts with `strings`.
- Supports both eMMC and SPI-NAND targets (`isp_main_storage`). For eMMC, the
  script writes a GPT with these partitions, in order: uboot1, uboot2, env,
  env_redund, ecos, kernel, rootfs, opt, spsdk (48 MiB), spapp (27 MiB), nvm, pq,
  logo, tcon, iop_car, iop_sby, runtime_cfg, vi, isp_logo, vendordata, pat_logo,
  version_info, vd_restore, anm_logo, pic, userdata. To get exact sizes, grep
  `setenv partitions` in the `strings` output.

**`GEMINI_PACK.BIN`** (~72 MB): field-update package that wraps `ISP_UPDT.BIN`.
- The header begins with magic `GEMINI\0`. Fields seen: build type `QA` at 0x40,
  version string `12.0.1.0.0.0.0.0` at 0x80, inner filename `ISP_UPDT.BIN` at
  0xC0, and an `MD5SUM` record at 0xE0, followed by more MD5 entries.
- It carries a small "Gemini_ISP_image" init script. The script supports loading
  from usb, mmc or nvm, then `fatload`s the main update script from an offset
  inside the file and `source`s it.

## Extraction (already done, output in `extracted/`)

```sh
# 1. eMMC ISP script lives at 0x5852000, length 0x8800 (offsets from the init script at 0x100000)
dd if=ISPBOOOT.BIN of=extracted/isp_script_emmc.img bs=4096 iflag=skip_bytes,count_bytes skip=$((0x5852000)) count=$((0x8800))
strings -n 2 extracted/isp_script_emmc.img > extracted/isp_script_emmc.txt
# 2. carve every partition by replaying the script's fatload/set_emmc_blk pairs
python3 -I tools/carve_isp.py ISPBOOOT.BIN extracted/isp_script_emmc.txt extracted/parts
# 3. squashfs (lzo) partitions unpack with 7z (3 ld-lsb symlink errors in spsdk are harmless)
7z x -snld -oextracted/fs/spsdk extracted/parts/spsdk.img
```

Runtime mount points (from `rootfs/init.rc`): `spsdk` → `/usr/local`, `spapp` →
`/application`, `nvm` partition → `/media/flash/nvm` (persistent state: paired
lists, settings, runtime copies of configs). The image ships `nvm` empty.

`tools/dis.py LIB.so MANGLED_SYMBOL` disassembles one Thumb function with
`llvm-objdump` and resolves PIC string references (`ldr rX,[pc,#n]` + `add rX,pc`).
Setting keys are `SetupStrIdConst::*` globals reached through the GOT: resolve
them by matching `GOT base + literal` against `readelf -rW`.

## Bluetooth / phone-projection stack

Launcher modules (`spapp/lib/module/lib{bluetooth,carplay,androidauto}module.so`)
→ `bluetooth_server` (Sunplus `BTSrv_*` API, `libbluetooth_service.so`, configured by
`spapp/etc/bluetooth/bluetooth_config.xml`) → `libGbtsTask.so` → `gocsdk` (GOC stack,
text protocol over `/dev/goc_serial`, settings in `/media/flash/nvm/btDefSetting.json`)
→ RTL8821CS on `/dev/ttyS2`. CarPlay keeps an MRU list of phones in NAND
(`CarPlayDeviceManager::addDeviceToNand`) and reconnects to entry 0 at boot.

Android Auto (what the owner uses, two Android phones) differs: the BT deny rule
during a session is A2DP-only (mask 0x4) on the active phone, so a second phone
can stay BT-connected. Switching phones is implemented in
`AndroidAutoModuleImpl::changeAADeviceConnectState` (exit current, then activate
target) and is reached only from the `device` activity (`libdevice.so`). The
home launcher refuses to open Bluetooth while a projection is active
(`HomeView::checkBtDevice`, "CarPlay/AndroidAuto/HiCar... is connected. Can't
enter Bluetooth"). AA's own Exit tile (video focus NATIVE) does hide AA
(`videoFocusRequestHandler` → `internalAndroidAutoHide`).

Phone-chooser popup: `ComDeviceSelect` ("Devicelist", `libcomviews`) via
`BaseControl::showDeviceSelectDialog(type, state)`; shown only for state 2. Opened
when the home-screen AA icon is tapped (`HomeView::checkAAIsConnected` → SysEvent 6
→ `AndroidAutoModuleImpl::getAADevActivitedState`: 0 = a phone is active, 2 = ≥2
online and none active, 4 = handled/auto-started the single phone). Rarely seen
because `AndroidAutoModuleImpl::attached()` auto-activates a wireless phone as soon
as nothing is active: flag `this+0x9e` (AutoActiveWifiAA, default 1, no UI sets it)
→ `internalActivateRequest` @0x2b8c6, plus a fallback `changeAADeviceConnectState`
@0x2ba80 for the phone whose BT RFCOMM handshake just happened.

## Running code on the display (no flashing)

`rootfs/etc/usb_action_8368-U` (the active mdev handler) runs `/gemn_auto.sh`
from the root of any inserted USB stick as root, with no arguments (derive the
stick path from `$0`), and logs to `log_mdevscr_usb.txt` on the stick. Needs a
partitioned FAT/exFAT stick (DEVTYPE=partition, ACTION=add). It runs inside the
hotplug handler, so do the work in a background subshell and exit at once. The
hotplug environment has no `LD_LIBRARY_PATH`: export init's value before calling
SDK tools (see `usb/phase1-diag/gemn_auto.sh`).
Scripts live in `usb/`. `usb/phase1-diag/` is log collection, with read-only
binder queries. It is read-only unless the stick holds a flag file:
`connect_second_phone` or `restart_launcher`. Each flag opts in to one active
step and is renamed to `.done` first. `remote_shell` (see "Remote shell") is the
exception: it is not renamed.
Logging: default config sends logs to UART only; AA service, `libspandroidauto`
(inside Launcher) and BT service log to logcat (`/usr/local/bin/logcat`), but the
Qt modules' qDebug goes to the console, not logcat.

## Two-phone AA patch plan (owner chose "start first phone, offer switch")

When a second wireless phone attaches while one runs AA, open the chooser popup.
AA module: in `attached()` "already active" path (@0x2ba7a) set a pending flag +
emit a signal; `getAADevActivitedState` returns 2 once when pending. Home screen
lib (imports `ModuleManager::self`, `BaseControl::getInstance`,
`showDeviceSelectDialog`): connect that AA signal to `HomeView::srcItemSelected`
(same path as tapping the AA icon). Test by bind-mounting patched libs from USB
and restarting Launcher. Unverified: second phone attaching while the first is
active (phase 1 logs), popup visible over the AA video layer.

`tools/xref.py LIB.so [REGEX]` maps every PIC string reference to its function,
which is the fastest way to find the code behind a log or UI message.

## Phase 1 results (run 1, analysed 2026-11-20)

Raw output: `usb/results/aa_diag_19700101_000009/` (gitignored: phone names, BT
addresses). Items marked "rootfs" come from `extracted/fs`, not the logs.

1. **Partial run.** `STARTED`: `started Thu Jan  1 00:00:09 UTC 1970`. The stick
   was in at power-on, so the script ran 9 s after boot. The clock is unset (1970),
   so log times are seconds since boot. `DONE` and `ps_end.txt` are missing, which
   means the 20-minute loop never finished (power cut or stick pulled). The static
   snapshot worked. `logcat_snapshot.txt`, `logcat_live.txt` and `service_list.txt`
   contain only `error while loading shared libraries: liblog.so ...`, and
   `getprop.txt` the same for `libcutils.so`. The mdev hotplug environment has no
   `LD_LIBRARY_PATH`, and all SDK tool libraries are in `/usr/local/lib`. **USB
   scripts must export the init `LD_LIBRARY_PATH` (item 4) before calling
   `logcat`, `getprop`, `setprop` or `service`.** The stick is at `/tmp/sp/mnt/sda1`.
2. **Second phone: unanswered.** No logcat was captured, and the 9 s snapshot came
   before any phone connected. At that point `aa_manager_service`,
   `bluetooth_server`, 2× `gocsdk`, `hostapd /media/flash/nvm/softap.conf` and
   `udhcpd` (wlan0) were already running. Needs a re-run. `gemn_auto.sh` now
   exports `LD_LIBRARY_PATH` and polls SoftAP stations (`net_live.txt`) and
   dmesg every minute.
3. **Boot race: unanswered** for the same reason. With the stick in at power-on,
   the live capture covers the boot race.
4. **Launcher.** pid 717, cmdline `/application/bin/Launcher --dfb:no-layers-clear`
   = init service **`ncLauncher`**. `/sbin/start_touchcali.sh` starts it with
   `setprop ro.start.ncLauncher 1` (non-r-type touch panel). `Launcher` (same
   binary, no argument) is used only right after touch calibration. `tdLauncher`
   is unused. All three are `disabled oneshot` (rootfs), so init will not respawn
   a killed Launcher.
   - **devicewatcher reboots the display without a Launcher.** The init service
     `devicewatcher` (`spsdk/bin/devicewatcher`, disassembled) sleeps 20 s, then
     every 5 s runs `system("pgrep Launcher>/dev/null")`. If that fails, it
     sleeps 1 s and calls `reboot`. BusyBox 1.29.3 `pgrep` matches `argv[0]`.
     So a bare stop/start of `ncLauncher` reboots the display.
   - **Restart method:** `restart_test` in `usb/phase1-diag/gemn_auto.sh`.
     1. Keep the placeholder `/tmp/aa_patch/Launcher/sleep 600` (a symlink to
        busybox) alive, and check that `pgrep Launcher` lists it.
     2. Stop the old Launcher.
     3. Start the new one directly, with the old one's environment and argv
        (from `/proc`), so its console output goes to a file.
     4. Kill the placeholder 5 s later. If the new Launcher then dies,
        devicewatcher reboots the display, which is a free recovery.
     5. Stop the old session's `aa_accessory_service`. Otherwise it outlives the
        Launcher and the phone hangs on "connecting" (runs 2 and 5). Not yet
        verified to bring AA back.
   - `libspandroidauto` runs inside the Launcher, so a restart ends the AA
     session and the phone has to reconnect.
   - **Environment** (`launcher_env_717.txt`) = `init.environ.rc` +
     `init.gui.rc` + the service's `SDK_*_START`. It starts with
     `LD_LIBRARY_PATH=/media/flash/nvm/lib:/lib:/usr/lib:/usr/local/lib:/usr/local/qt/lib:...`
     and `PATH=/media/flash/nvm/bin:...`. Both nvm dirs are absent: a built-in
     override that would persist across reboots.
   - **Mounts.** There is one mount namespace and no chroot: rootfs symlinks
     `/application`, `/usr/local`, `/media` and `/mnt` into `/tmp/sp/`.
     - `/tmp/sp/application`: squashfs ro on `/dev/blockrom11`.
     - `/tmp/sp/usr/local`: squashfs ro on `/dev/blockrom10`.
     - nvm: yaffs2 rw on `/dev/mtdblock12`, 5.7 MB free.
     - stick: vfat, not noexec.
   - **Patch targets.** The maps show the Launcher loads
     `application/lib/module/libandroidautomodule.so`,
     `.../activity/default/libhomelauncher.so`, `.../activity/libdevice.so`,
     `.../libcomviews.so.1.0.0` and `usr/local/lib/libspandroidauto.so.4.1.7`.
   - **Patch method:** copy `X.so` to `/tmp/aa_patch/` (tmpfs, so pulling the
     stick cannot crash the Launcher), then
     `mount -o bind /tmp/aa_patch/X.so /tmp/sp/application/lib/.../X.so` (gone at
     reboot), then restart as above. Proof that it worked: in the new Launcher's
     maps, the library's device changes from `102:0b` (blockrom11) to tmpfs
     `00:xx`. The hardware watchdog is fed by a separate `sp_wd_usr -t 11`, not
     by the Launcher.
5. **Properties and settings.** `getprop` failed (item 1). From the rootfs:
   - Android-style init with the property area at `/dev/__properties__`.
     `setprop` goes through `/dev/socket/property_service`, which `libcutils`
     opens directly, so the tools work outside init.
   - `default.prop`: `ro.debuggable=1`, `ro.main.storage=nand`.
   - Boot stages: `ro.sdkstep0/1.start`, `ro.sdklate.start`,
     `ro.systemstartup.done`. Optional servers start with `<svc>.start=1`, for
     example `aaserver.start` → `aa_manager_service`.
   - **App settings:** `libsysset` `DataSaveControl` writes QSettings INI files
     under `/media/flash/nvm/Sunplus/`. `SETUPMENU.ini` (709 B) is
     `read/saveSettingData`, the `SetupStrIdConst::*` keys, also read by the AA
     module. `PluginsInfo.ini` (4.3 KB) holds per-plugin state. `ResumeInfo`,
     `HomeInfo`, `spFactory`, `spTouchConfig` and `spPhysical` are not created yet.
   - Other nvm files: `goc/` (`bt_conf.ini`, `sc_db.db`, `libGbtsDriver.so`),
     `as_server/*.xml`, `phoneBook.xml`, `peer_devices.txt` (empty; networkmanager
     `PEER_DEV_STORE_FILE`), `udhcpd_wlan0.leases`, and `log.cfg` (same size as
     `log_default.cfg`, UART only). No `btDefSetting.json` yet.

## Restart test results (run 2, one phone, analysed 2026-11-20)

Raw output: `usb/results/aa_diag_run{1,2}_19700101_000009/` (gitignored). The run
was with one newly paired phone. Logcat, getprop and `service list` all worked.

- **Boot connect (uptime):**
  - 9.7 s: BT RFCOMM, then the `[AAS][AndroidAutoBTService]` version
    exchange; it sends SSID/BSSID/password over RFCOMM.
  - 11.0 s: the phone joins the SoftAP (hostapd event 10).
  - 12.2 s: TCP to 192.168.0.1:8765, `aa source connected`, and
    `aa_accessory_service` is spawned for the session (`switchDevice ...`).
  - About 2.5 s from RFCOMM to AA. `activate failed:switching[...]` appears at
    every boot and is harmless.
- **Patch loop proven.**
  - Both bind mounts took effect: the new Launcher maps the libraries from tmpfs
    `00:0e`.
  - devicewatcher did not reboot during the swap: old pid stopped at 193 s,
    new one started at 194 s.
  - The new Launcher ran the home screen, and its console capture
    (`launcher_console.txt`) holds the Qt modules' qDebug, e.g. `[HomeView]`
    and `[AndroidAutoModuleImpl]`.
- **AA did not come back after the restart.**
  - `aa_accessory_service` (the per-session process holding the phone's TCP
    session) survived. It logged `client died,pid[...]`, then
    `send notify fail:notifier missing!!!` on every event.
  - The new Launcher never re-sent `bindTo service:[androidauto.accessory]`, and
    tapping AA gave `aa is not connected` / `take activation source fail!`.
  - BT came back by itself. A phone BT toggle produced a new RFCOMM and the
    version exchange, but `aa_manager_service` stopped there: no Wi-Fi info, no
    start. It probably still saw the old session as active.
  - Phone Wi-Fi toggle: hostapd event 11 (disconnect), then nothing.
  - A power cycle restored everything (run 2: AA at 11 s).
- **`aacmd`** (`/usr/local/bin/aacmd`) is a CLI for `aa_manager_service`
  (`--getDeviceList`, `--active`, `--AAstop`, ...), but **it segfaults on every
  call** (run 5). It connects to `androidauto.manager`, then fails to bind the
  `androidauto.accessory` sub-service (`no such sub service!!!`) even while a
  session runs, and crashes. It is not usable as shipped.

## Run 5 results (two phones, analysed 2026-11-21)

Raw output: `usb/results/aa_diag_run{3..6}_*` (runs 3, 4 and 6 are brief ignition
cycles). Phone A is the phone paired on 2026-11-20; phone B is the owner's
long-time phone.

- **Phone B never connected**, in any of the four boots: no ACL, no SoftAP
  association, never offered to AA. The display's auto-connect
  (`AutoConnConfig.AutoConnectDeviceNum` = 1) connects only the most recent
  phone, then logs `Connect OK.So stop auto connect.`. Phone B has to connect by
  itself, and toggling its Bluetooth did not reach the display.
- **The restart worked again** (bind mounts from tmpfs, no reboot). AA did not
  come back: `aacmd --AAstop` segfaulted, so the old session stayed (same as
  run 2).
- **Launcher console after the restart:**
  - The AA module logged `attached ... wirelessDeviceBtMac`, then
    `changeAADeviceConnectState`.
  - Every AA-icon tap gave `showDeviceSelectDialog 3` and `4`.
  - The BT-phone tile was refused with `Phone has already connected,can't into
    "btphone"`.
- **Bluetooth over binder** (`service call spbluetooth CODE ...`):
  - The real client is `spbt::BpBlueToothImpl` in `libspbluetooth.so`. The
    `BpBlueTooth` methods are stubs that only log "bt lib interface is
    underfined".
  - The server is `BnBlueTooth::onTransact` in `libbluetooth_service.so`:
    `checkInterface`, then a `tbh` on code-2.
  - The parcel is the 6 address bytes as raw `Parcel::read` (= two `i32`;
    `service` uses `atoi`, so bytes >= 0x80 need a negative value), then
    `i32` profile.
  - Codes: 12 `btSrv_startAutoConnectionAddr(addr)`, 15
    `btSrv_connect(addr, profile)` (reply: ret), 17
    `btSrv_getConnectionState(addr, profile)` (reply: state, ret).
  - States 0/1/2 = disconnected/connecting/connected. Profile 0 = HFP,
    2 = A2DP (from logs).
  - Verified in the binaries: `spbt::BlueTooth::btSrv_getConnectionState`
    logs `pstBtAddr` bytes in memory order (`ldrb [r4,#0]` is the first `%x`).
    The `service` tool is AOSP's: it reads the descriptor
    (`INTERFACE_TRANSACTION`), writes it with `writeInterfaceToken`, uses `atoi`
    for `i32`, and prints with `Parcel::print`.
  - Below that, `libbt-ipc.so` drives `gocsdk` over `/dev/goc_serial`.
- **Next run, hands-off:**
  - Start the car with both phones, touch nothing for 14 min, switch off.
  - `gemn_auto.sh` polls both phones' BT state every minute (`bt_state.txt`).
  - With the flag `connect_second_phone`, at 150 s it connects phone B over
    binder while A runs AA (`second_phone.txt`). It uses profiles 2, 0, 3,
    the order the display's own device list used in run 7. Every binder call's
    raw reply goes to `binder_calls.txt`.
  - With `restart_launcher`, at 360 s it restarts the Launcher and ends the
    stale `aa_accessory_service`.

## Runs 7 and 8 (two phones, analysed 2026-11-21)

Raw output: `usb/results/aa_diag_run{7,8}_*`. Both runs reached `DONE` (13 min).

- **Script bug:** every BT poll failed with `awk: cmd. line:4: Call to
  undefined function`. BusyBox 1.29.3 awk parses `a (x)` as a call to `a()`.
  So no phones were discovered and `connect_second_phone` skipped. The awk
  programs are now shell/sed. `usb/test_busybox.sh` now runs the tests under
  BusyBox 1.29.3. With today's tests, the run 7 script fails there with the
  car's exact awk error.
- **Session process:** `aa_accessory_service`'s cmdline is all NUL bytes (ps
  shows `{aa_accessory_se}`), so `pgrep -f` misses it. `aa_session_pids` reads
  `/proc/*/comm` instead. That is certain, whereas `pgrep` on an empty argv[0]
  cannot be reproduced off the device.
- **Restart:** worked a third time. AA again did not come back, since the stale
  session was not stopped.
- **Phone B over AA (run 7):**
  - At 9:44 the screen's BT device list connected phone B (`btSrv_connect`
    profiles 2, 0, 3).
  - Phone B opened the AA RFCOMM and did the version exchange (9:57, retried
    10:50).
  - `aa_manager_service` stopped there (no Wi-Fi info, no start), just as for
    phone A after restarts, presumably because a session (here stale) was
    active.
- **Boot rule confirmed (run 8):** after phone B had been connected last, the
  display auto-connected only phone B at boot (AA in about 2 s), and phone A
  never connected. The most recently connected phone wins, and the other is not
  tried.

## Live session findings (2026-11-22, remote shell, two phones)

First live session: MacBook on the car hotspot (USB/Bluetooth tether for its own
internet), remote root shell into the display. Hugely productive; several things
only reproducible on-device.

- **Remote shell works** end to end (root, over `remote.sh`). This is now the
  way to develop the patch: bind-mount a patched lib, restart, read the result
  in seconds instead of 14-minute stick runs.
- **`service` tool bug (critical):** it runs every argument through getopt, so a
  **negative** `i32` (phone A's address happens to encode to a negative word) is
  read as options (`invalid option -- '5'`). Fix: `POSIXLY_CORRECT=1` makes getopt stop
  at the first non-option (`call`). Applied in `bt_call`.
- **Parcel values are little-endian:** the device prints word value 2 as
  `02000000`, not `00000002`. `parcel_word` now decodes byte order. Both bugs
  were invisible to the off-car stub (it used neither getopt nor real byte
  order); the BusyBox container + the two unit fixtures now cover them.
- **The collect loop can stall** if a binder call blocks (seen when manual calls
  collided with the minute poll). Binder calls now go through `bounded` (busybox
  `timeout -t`).
- **Stock two-phone behaviour (the key result).** With phone A (the most-recently
  connected phone) on AA:
  - The display's auto-connect only ever pulls the most-recent phone; a
    `btSrv_connect` to the second phone from the display gets **no response** —
    the phone must initiate.
  - When the owner connected the second phone from the phone's own BT
    screen, it did the RFCOMM + AA version handshake and then the display **left
    it pending**: no new session, no switch, **no chooser**. The phone showed
    "to continue select AA on your vehicle screen"; the display stayed on A.
  - So the stock firmware never offers the choice. That is exactly the gap the
    patch fills (open `ComDeviceSelect` when a 2nd phone attaches while one is
    active). Confirmed on hardware.
- **Restart mid-session → black screen.** When the restart test fires while AA
  is live, pressing AA afterwards shows a black screen (video/session handoff
  broke). A power cycle fully clears it (bind mounts, restarted Launcher, our
  changes). Don't run the restart step while AA is actively being watched.
- **Caveat for unattended runs:** the automated stick steps and a live session
  will collide (both drive the same services). Use one or the other, not both.

## Remote shell (live access from a PC in the car)

Set up with stick flag `remote_shell` plus a `remote_token` file (32 hex chars,
copied from gitignored `usb/secrets/remote_token`). `gemn_auto.sh` then serves
a root shell.
- **Server:** busybox `tcpsvd` on 192.168.0.1:5299, the display's address on its
  own hotspot (SSID `CAR-WiFi-xxxx`; the runtime password is in the AA logs and
  stays out of git).
- **Gate:** each connection runs the script with `--gate`. The first line must
  be the token; the rest runs in `sh` with the display's `LD_LIBRARY_PATH` and
  `PATH`.
- **Lifetime:** the flag is not renamed. The shell runs while the flag is on
  the stick, comes back after a reboot, stops when the stick is pulled, and
  never persists on the display. Connections are logged to `remote.txt`.
- **Why the token:** the hotspot password is weak, and every phone that ever
  did wireless AA knows it.
- **PC side:**
  - Join the Mac's Wi-Fi (`en0`) to the car hotspot (`networksetup
    -setairportnetwork en0 SSID PASSWORD`).
  - Run `sh usb/phase1-diag/remote.sh 'commands'`. It sends token + commands +
    `exit` with `nc -w 30`.
  - Claude Code needs internet meanwhile: USB tethering from a phone. Its mobile
    data keeps working while it runs AA over Wi-Fi.
- **Tests:** the end-to-end remote checks (real `tcpsvd`/`nc` on 127.0.0.1) run
  only in `usb/test_busybox.sh`.

## Chooser patch — TESTED LIVE: chooser works; switch blocked by restart damage (2026-11-22)

Loaded the patched `libandroidautomodule.so` live (bind-mount over the original +
Launcher restart) with two phones online. Results from the Launcher console:

- **The chooser works.** With two online AA devices, tapping AA produced
  `showDeviceSelectDialog 2` (the chooser state) and the popup appeared listing
  both phones. Exactly the patched path: active case → size logic → state 2.
- **Selecting a phone invokes the real switch:** `changeAADeviceConnectState
  "<pixel9>"` → `internalActivateRequest`. The patch + existing UI wire up end to
  end.
- **But the switch's activation fails:** `take activation source fail!` (12×).
  This is **restart damage**, not the patch — `internalActivateRequest` is stock
  code and fails only because the mid-session Launcher restart leaves AA's
  activation/resource state broken (same root cause as the earlier black screen).
  Auto-activation of one phone works after killing the stale session; only the
  switch-to-the-other fails.
- **Also learned:** the second phone stays *pending*, not online, so size stays 1
  — UNTIL the stale `aa_accessory_service` is killed, which makes BOTH phones
  re-attach as online (`get online devices: Pixel 9 Pro + Pixel 11 Pro`). So the
  two-online state the chooser needs only appears after clearing the stale session.

**Verdict:** the one-byte patch is validated for showing the chooser. The switch
can only be confirmed on a **clean boot** (patch loaded at boot, no restart
damage). Two ways to get there, next:
1. **Test:** add a `patch_chooser` opt-in to `gemn_auto.sh` that, early at boot
   (~9 s, before AA sessions settle), bind-mounts the patched lib, restarts the
   Launcher, and kills stale sessions — aiming for a clean patched Launcher
   without mid-session damage. Reversible (no flag = stock).
2. **Permanent install:** flash a patched `spapp` partition (the patch is one byte
   in that squashfs). Loads cleanly at boot, no restart. Riskier; keep the stock
   image to re-flash.

Evidence: `usb/results/aa_diag_run*/chooser_patch_test_console.txt` (gitignored).

## INSTALLED: chooser patch flashed to spapp (2026-11-23)

The car now runs the patch from flash; no stick, no restart needed. Verified
on the car after a reboot (run 21): the original Launcher (pid 717) maps
`libandroidautomodule.so` from `102:0b` (blockrom11) with the patched md5, no
bind mounts, no resource exceptions, and the chooser switched Pixel 11 → Pixel 9
→ Pixel 11 (`switchDevice` at 1:34 and 1:46).

- **Image:** `sh usb/patches/make_spapp_image.sh` → `usb/patches/spapp_patched.img`
  (md5 `b015cc32…`; stock `spapp_stock.img` md5 `c86f4ed4…`, both gitignored).
  It dumps stock with `unsquashfs -pf`, swaps the lib bytes in the dump, rebuilds
  with the stock options (lzo1x_999 level 9, 32 KiB blocks, no exports,
  mkfs-time 1770262022). Check: the unmodified dump rebuilds to stock byte for byte.
  The patched image differs from stock in 2 bytes, inside one erase block (155).
- **Storage:** SPI-NAND, `spapp` = `mtd11` (27 MiB, 128 KiB erase blocks, 0 bad
  blocks), squashfs read raw through `blockrom11`. Before flashing, the car's
  partition was byte-identical to `extracted/parts/spapp.img`. The display has
  `nanddump`/`nandwrite` but no erase tool; `/dev/mtdblock11` erases and writes
  per block itself.
- **How it was flashed (live, remote shell):** images on the stick, md5-checked on
  the display; dry run with `block_matches` (only block 155 differs);
  `sync_blocks spapp_patched.img /dev/mtdblock11 131072` (writes only differing
  blocks, reads each back after dropping caches); independent check with
  `nanddump -s $((155*131072)) -l 131072` (**not** `-o`: in BusyBox `-o` *adds*
  OOB) and md5 of the used region; then reboot.
- **Stick flags for later:** `flash_spapp` (writes `spapp_patched.img`) and
  `restore_spapp` (writes `spapp_stock.img`) run first at boot, refuse an image
  with the wrong md5, write only differing blocks, verify, reboot
  (`write_spapp`). **To go back to stock:** stick with `spapp_stock.img` + an
  empty `restore_spapp` file, power on.
- **A vendor firmware update** (GEMINI_PACK / ISP) rewrites spapp and drops the
  patch; a different version needs the patch re-made against its lib.
- `untake fail` on MainScreen/MainAudio when a phone exits is stock and harmless
  (the module releases twice).

## TWO-PHONE SWITCH WORKS (run 18, live, 2026-11-23)

Stick: `patch_chooser` + patched lib + the `restart_resourcemanager` fix.
`chooser_patch.txt`: `resourcemanager restarted` at 12.82 s, patched Launcher at
12.85 s. No `resource exception` all boot; every Activation take succeeded.
- Pixel 11 came up on AA by itself (Activation take at 25 s).
- Pixel 9 connected from the phone's BT screen. Unlike before, it went
  **online**, not pending (`get online devices: Pixel 9 Pro, Pixel 11 Pro`).
- AA icon → chooser (`showDeviceSelectDialog 2`) → tap Pixel 9 →
  `usr selects id <Pixel 9>` → `AA try to switch` → Pixel 11 exits
  (5:29.7 untake) → 1 s → Activation `take success` (5:30.7) → Pixel 9 session
  + MainScreen (5:36.3). About 7 s from tap to picture.
- Switched back to the Pixel 11 the same way: take at 6:29.7, screen at 6:30.5.

So the whole feature is: the one-byte chooser patch + a restart that keeps
resourcemanager clean. The stock switch code and the chooser's row→id mapping
are both fine (run 17's `AA try to switch Pixel 9 Pro` already showed the right
id). Remaining: decide the permanent install (keep loading from the stick at
boot, or flash a patched `spapp` so no restart is needed); optionally mark the
active row in the chooser (tapping the active phone exits AA, stock behaviour).

## ROOT CAUSE (2026-11-23): every restart poisons resourcemanager

This supersedes the "NOT restart damage" verdicts and cause #1 below. `take
activation source fail`, AA not coming back after a restart (runs 2, 5, 7) and
the black AA screen are all **one bug in our restart method**, not in the
firmware's switch logic.

- **The failing call.** `internalActivateRequest` (reason 1, the switch path):
  if the module's local `Activation` state is not 2, it calls `take()` on the
  `Activation` `resourcemanager::ResourceHolder` (`this+0x18`, set up in
  `initResourceHolder`; `this+0x8` = MainScreen, `this+0x10` = MainAudio). If
  `take()` returns false, it logs `take activation source fail!`.
  `CResourceHolder::take()` (`libresourcemanager_client.so`) is a synchronous
  binder call to the `resourcemanager` daemon, so the daemon decides.
- **The daemon** (`spsdk/bin/resourcemanager`, init service `resourcemanager`,
  binder name `ResourceManager`; resources MainScreen, MainAudio, RearAudio,
  Activation). When the owner of a taken resource dies, it logs
  `update, taked owner disappear` and sets a per-resource exception flag
  (`strb 1,[silo,#0x54]` @0x1aed2). `ResourceSilos::take` then refuses at once
  with `resource exception`. **Only the silo constructor clears the flag**
  (@0x1c794), so the resource stays dead until resourcemanager restarts (a reboot).
- **Why every restart hit it.** The Launcher is resourcemanager's only client
  (13 `associate` calls, all from the Launcher, in every run). It takes
  MainScreen at ~8.8 s after boot and Activation when AA starts (~9.7–10.9 s).
  Logcat for runs 1, 5 and 7: the restart is followed by
  `[Activation]resource exception` + `[MainScreen]resource exception`, then every
  take by the new Launcher's pid fails. The "clean-boot" restart at 12.9 s came
  after both takes, so it was poisoned too. Pixel 11 still came up at boot,
  presumably through a path that skips `take()` (the switch path cannot).
- **Fix (built, tested off-car):** `restart_launcher` now calls
  `restart_resourcemanager` between stopping the old Launcher and starting the new
  one: `setprop ctl.stop resourcemanager`, wait for `init.svc.resourcemanager=stopped`,
  `ctl.start`, wait for `running` and for `service check ResourceManager` to
  report it found. If that fails it logs the failure and starts the Launcher
  anyway (if the Launcher then dies, devicewatcher reboots the display).
  Unit-tested against a stub init under BusyBox 1.29.3, dash and macOS sh.
  Not yet run on the car.

**The switch logic itself, decoded (stock, looks correct):**
`AndroidAutoModuleImpl::changeAADeviceConnectState(id)` @0x25b08:
1. target = `getDeviceWithBtMac(id)`, then `getCurActivatedMD()` and
   `getCurActivatedBtMac()`. Logs `AA try to activate Device Name: <target>`.
   This line names the **requested** phone.
2. No phone active (name `"NULL"` or empty): `internalActivateRequest(target, 1)`.
3. `id` = the active phone: logs `AA try to exit`, calls `pAaInstance->vfn+0xc8(1)`
   (exit) and returns. **Tapping the active phone in the chooser ends AA.**
4. Otherwise: logs `AA try to switch`, exits the current phone (same call), then
   `sleep(1)`, then `internalActivateRequest(target, 1)`.

The `wait <pid> exit, number j` loop is in `aa_manager_service` @0x1a154: it
sends SIGTERM to the session process, polls `waitpid(WNOHANG)` 251 times with no
sleep, then sends SIGKILL. So the old session is always gone quickly, and the
1 s sleep should be enough once `take()` can succeed.

**Next car test (remote shell or stick):** `patch_chooser` + patched lib, boot,
check that `chooser_patch.txt` says `resourcemanager restarted`, connect the
second phone, tap AA, pick the **non-active** row. Expect `AA try to switch` →
no `take activation source fail` → the other phone comes up. Also check that
`restart_launcher` now brings AA back after a restart (runs 2/5/7 never did).
If the switch works, the remaining work is cosmetic (mark the active row) and the
permanent install (flash `spapp`).

## Switch RE: findings (2026-11-22) — the switch is a multi-part problem

> Superseded in part by "ROOT CAUSE (2026-11-23)" above: cause #1 below is wrong.
> The resource is `Activation`, the take is refused by resourcemanager after the
> restart, and the old session's exit is fast.

Reverse-engineered the switch path across three libs. The "activation source" is
concrete, and the failure has (at least) two independent causes.

**The activation resource** (`libandroidautomodule.so`):
- `internalActivateRequest` @0x24ea0 acquires an activation resource via
  `curResoureStateGetting`/`curResoureStateSetting` @0x220d0. The resource is
  **MainScreen (video) + MainAudio** (the setter switches the audio channel via
  `Setting::switchAudioChannel`).
- Strings on the failure paths: `'Activation resource is already take'` and
  `'take activation source fail!'` (@0x253da). It fails when the resource is still
  held by the currently-active phone.
- `changeAADeviceConnectState` is meant to exit the current phone (release
  MainScreen/MainAudio) then activate the target. In the test the exit spin-waits
  (`[AndroidAutoSubServiceController] wait <session> exit, number j = 1..502`) and
  the target's `internalActivateRequest` runs before the resource is free → fail.
  So cause #1 is a **resource-handoff ordering/race**: activate-target runs before
  exit-current has released MainScreen/MainAudio.

**The chooser → device mapping** (`libcomviews.so`):
- The chooser is `ComDeviceSelect(QStringList devices, type, ...)`. A tap →
  `ComDeviceSelect::itemClied(QModelIndex)` → reads the row's device id → logs
  `[ComDialog] usr selects id <id>` → `changeAADeviceConnectState(id)`.
  `refreshDeiviceList(activeId, QHash<id,name>)` builds the list and knows the
  active id; `indexOfDevId(id)` maps id↔row.
- In the test the id passed was the **active** phone (Pixel 11), not the second —
  so cause #2 may be a **row→id mapping** issue (or the user tapped the active
  row; the active one may not be visually distinct). Unconfirmed which.
- The same switch is also driven by `DeviceControl` in `libdevice.so`
  (`changeAADeviceConnectState` @0x18b24), the device activity that has no menu
  entry — compare its sequence; it may release the source first.

**Assessment:** unlike the chooser (one byte), the switch needs real logic
changes (sequencing the resource handoff, and possibly the chooser mapping),
likely across libandroidautomodule + libcomviews. Not a quick byte-patch.

**Cheapest next step to direct the RE — a live disambiguation test:** with two
phones online and the chooser up, tap each row in turn and read
`[ComDialog] usr selects id <id>` + the following `changeAADeviceConnectState` and
`internalActivateRequest`:
- If tapping the non-active phone logs the OTHER id but still `take activation
  source fail` → it's the resource handoff (cause #1); focus there.
- If it logs the ACTIVE id → it's the chooser mapping (cause #2); focus on
  `itemClied`/`refreshDeiviceList`/`indexOfDevId`.

**Manual workaround available today (no patch):** to switch from phone A to B,
disconnect A's Bluetooth on phone A; the display then auto-activates the single
remaining phone (B). Clunky but works, since single-phone auto-activation is fine.

## Clean-boot test RESULT: chooser works, switch fails on its own (2026-11-22)

> Corrected 2026-11-23: it **was** restart damage. The 12.9 s restart came after
> the old Launcher had taken MainScreen and Activation, so resourcemanager had
> flagged both as exceptions (see "ROOT CAUSE" above).

Ran `patch_chooser` at boot: patch bound at uptime 10.6 s, Launcher restarted at
12.9 s, stale session cleared at 19 s, Pixel 11 activated cleanly (**no** take-
activation-fail at boot). Then two phones online, tapped AA:

- ✅ **Chooser appears on a clean boot too** — the one-byte patch is solid.
- ❌ **The switch fails, and it is NOT restart damage.** Selecting a phone →
  `changeAADeviceConnectState` → `internalActivateRequest` → **`take activation
  source fail!`** (console line 2146), then `[AndroidAutoSubServiceController]
  wait <oldsession> exit, number j = 1..502` spin-waiting for the old session;
  the handoff never completes and no phone ends up active. Same failure as the
  mid-session test, so the restart was never the cause.
- ⚠️ The log showed `AA try to activate Device Name: Pixel 11 Pro` (the already-
  active phone) when the user meant the other one — the chooser's selection→device
  mapping may also be wrong.

**So there are two problems, and the chooser was only the first:**
1. Show the chooser — DONE (one-byte patch, validated).
2. Make the switch work — OPEN. Needs RE of the activation handoff:
   - `internalActivateRequest` @0x24ea0 — what "activation source" it takes and why
     line 2146 fails when another phone holds it.
   - `changeAADeviceConnectState` @0x25b08 — the exit-current-then-activate-target
     sequence and the `AndroidAutoSubServiceController` wait-for-exit loop.
   - How the chooser (`ComDeviceSelect`) maps the tapped row to a device id, since
     it activated the active phone, not the selected one.
   - Compare with how `libdevice.so` (the device activity) drives the same switch —
     it may do a step (release source / set pending) before calling
     `changeAADeviceConnectState` that the chooser path skips.

Console evidence: `usb/results/aa_diag_run11_*/launcher_console.txt` (gitignored).

## Clean-boot test option — BUILT (2026-11-22)

`gemn_auto.sh` gained `load_chooser_patch` + the `patch_chooser` stick flag, to
load the chooser patch at boot instead of mid-session (the mid-session restart
breaks AA activation; see above). The restart sequence is now the reusable
`restart_launcher` (placeholder → stop → start → kill stale sessions), shared by
`restart_test` and `load_chooser_patch`.

- **Stick needs:** `patch_chooser` (flag, consumed via take_flag — one load per
  boot) and `libandroidautomodule.so` (the patched copy from
  `make_chooser_patch.py`).
- **At boot** (~9 s, before AA settles) it bind-mounts the patched lib over the
  stock one and restarts the Launcher via `restart_launcher`, logging to
  `chooser_patch.txt` and the new Launcher's maps.
- **Caveat:** this is still a restart, just an early one. If the switch still
  fails with `take activation source fail`, the restart itself (not timing) is the
  cause, and the definitive clean-boot test is flashing a patched `spapp`.
- Tests cover `load_chooser_patch` (binds the patched lib; skips with none) under
  busybox 1.29.3, dash and macOS.

**Next test (remote shell):** stick with `patch_chooser` + patched lib, boot,
then connect a second phone, tap AA → chooser → pick the other phone → does it
switch (no `take activation source fail`)? If yes, the patch is fully working and
we flash `spapp` for a permanent install. If no, go straight to flashing to test.

## Chooser patch — the one-byte change (reference)

`usb/patches/make_chooser_patch.py` makes the chooser appear with two phones.
**One byte**, in `libandroidautomodule.so`, verified by disassembly:

- `AndroidAutoModuleImpl::getAADevActivitedState()` @0x27918 returns the state the
  home screen acts on when AA is tapped (0 = a phone active → go to it; 2 = show
  chooser; 4 = single phone, auto-start). With a phone active it returns 0, so a
  waiting second phone is never offered (confirmed live).
- At vaddr 0x27a22 the active case ends in `bne 0x27a02` (`d1 ee`); the fall-through
  is `return 0`. Flip it to an unconditional `b 0x27a02` (`e7 ee`, byte 0x27a23
  d1→e7) and the active case joins the size-based logic: two phones → returns 2
  (chooser), one phone → single-phone path (goes to AA). The home screen already
  shows the chooser for state 2, so nothing else changes.
- `getAADevActivitedState` is only called on the AA-icon tap (SysEvent 6), so the
  change only affects tapping AA — safe scope.

**Live test (remote shell):**
1. Patched lib on the stick (gitignored; regenerate with the script).
2. `cp <stick>/libandroidautomodule.so /tmp/aa_patched.so`
3. `mount -o bind /tmp/aa_patched.so /tmp/sp/application/lib/module/libandroidautomodule.so`
4. Restart the Launcher (placeholder + stop/start, as `restart_test`; from the
   HOME screen, not mid-AA, to avoid the black-screen seen when restarting during
   an active session).
5. Connect a second phone (phone-initiated), tap AA → the chooser should appear.
   Pick the second phone → it should switch (`changeAADeviceConnectState`).
6. Revert: unmount / reboot.

**Unverified:** that state 2 actually renders the chooser over the AA layer, that
picking a phone switches cleanly, and the single-phone tap still goes straight to
AA without a flicker (the active+size==1 case now calls internalActivateRequest).

## Live session 2 (2026-11-22, three phones): config is a dead end

Tested over the remote shell, fresh boot, three phones paired (Pixel 11/9/8):

- **Runtime auto-connect is OFF** (`AutoConnType=0`, `AutoConnectDeviceNum=1`),
  yet the Pixel 11 still connected — so phones connect by **reconnecting
  themselves**, not because the car dials them. Only the Pixel 11 auto-reconnected;
  the 8 and 9 did not.
- **The car cannot pull a phone in.** `btSrv_connect` (code 15) to both idle
  phones, profiles 2/0/3, got **no response** (logged, no RFCOMM, state stays 0) —
  seen in two separate sessions. The config idea (`AutoConnType=1` = auto-connect
  all bonded) uses this *same* outgoing-connect mechanism, so **Phase 1 config
  cannot make the idle phones connect. Abandoned.** Hands-free multi-phone needs a
  **phone-side** "connect automatically" setting per phone, which is the owner's
  call, not ours.
- **Chooser still does not fire with a second phone pending.** The owner connected
  the Pixel 8 from the phone (phone-initiated works): it did the RFCOMM + AA
  version handshake, then the display **left it pending** (one session, no switch).
  Tapping the AA icon just returned to the Pixel 11 — no choice. There is **no
  device-list anywhere in the menus** either, though the switch code
  (`changeAADeviceConnectState`) exists. So the chooser **must** be patched in.
- `getAADevActivitedState()` @0x27918 structure: `AOADeviceManager::size()` in r9;
  `size==1` path auto-activates the single phone (returns 4); with one active it
  returns 0 ("a phone active") so the home screen shows no chooser. The patch must
  make it return 2 (chooser) when a second device is online, or make `attached()`
  emit `sendAADeviceActiviteStateSignal` with the chooser state. **This is the only
  remaining path and is now Phase 1.** Build at the desk, test live (bind-mount the
  patched lib, restart the Launcher, tap AA) — ~10 min over the remote shell.

## Chooser patch: build plan (binary patch — config path abandoned, see above)

Goal: when a second phone is present, show the phone chooser instead of leaving
it pending. The UI already exists. (The config auto-connect idea below was tried
and abandoned — see "Live session 2"; kept for the function map.)

**What already exists in the firmware** (so the chooser may need little code):
- `ComDeviceSelect` chooser, shown by `BaseControl::showDeviceSelectDialog(type,
  state)` for state 2 (notes above).
- `AndroidAutoModule::sendAADeviceActiviteStateSignal(QString, SelectDialogState)`
  — a signal already carrying a chooser state.
- `AndroidAutoModuleImpl::getAADevActivitedState()` @0x27918 already returns
  0/2/4 (2 = show chooser); it reads `AOADeviceManager::size()` and
  `getCurActivatedMD()`.
- Decision point for a new attach: `AndroidAutoModuleImpl::attached()` @0x2b504;
  activation via `internalActivateRequest()` @0x24ea0; per-phone switch via
  `changeAADeviceConnectState()` @0x25b08. `setAutoActiveWifiAAMode(bool)`
  @0x24e08 controls the auto-activate-one-wireless-phone behaviour.

**Phase 1 — config (no binary patching), `usb/patches/make_two_phone_config.sh`:**
Patch `bluetooth_config.xml` (the runtime config; `bt_init_client` is started
with it) to auto-connect both phones at boot: `AutoConnectDeviceNum` 1→2,
`AutoConnStopCond` 1→0, and `AutoConnType` 0→1 **only if** the live runtime
value is still 0 (the shipped XML says 0 = disabled, yet auto-connect runs, so
read the runtime value first). Bind-mount the patched file over
`/tmp/sp/application/etc/bluetooth/bluetooth_config.xml` and restart the bt
stack (or reboot with the stick). Then test live: do both phones auto-connect,
and does tapping the AA icon with two online show the chooser
(`getAADevActivitedState` → 2)?

**Phase 2 — only if the chooser still does not appear:** the small binary patch
from the "Two-phone AA patch plan" section (make `attached()`'s already-active
path emit `sendAADeviceActiviteStateSignal` with the chooser state, or make
`getAADevActivitedState` return 2 when ≥2 are online). Develop it live via the
remote shell: bind-mount the patched lib, restart the Launcher, observe.

**On the owner's question (manual vs automatic):** the chooser pops up
automatically once the second phone *attaches* (completes its AA handshake). The
second phone must first *connect* over Bluetooth; today that needs a manual tap
on the phone (it did not auto-reconnect, and the car auto-connects only one).
Phase 1 aims to remove that manual tap by having the car connect both.

**macOS RE tools:** put binutils + llvm on PATH first:
`export PATH="/opt/homebrew/opt/binutils/bin:/opt/homebrew/opt/llvm/bin:$PATH"`

## Tooling on this machine

The tools need `readelf`, `nm`, `llvm-objdump`, `7z` and Python 3. On the Linux
box all are installed. On macOS, Apple's `nm`/`objdump` are not enough: install
`brew install llvm binutils sevenzip coreutils` and put the llvm and binutils
`bin` directories on `PATH` (for `llvm-objdump`, `readelf`, GNU-style `nm -D`).
Homebrew's 7-Zip command is `7zz`, and the extraction `dd` lines need GNU dd
(`gdd` from coreutils) because macOS `dd` has no `iflag=skip_bytes`.
`binwalk`, `unsquashfs`, `mkimage` and `dumpimage` were not installed on the
Linux box when this file was written. Use `xxd`, `strings`, `dd` and short Python
scripts to parse headers and carve out partitions. If extraction needs a missing
tool, ask before installing it.
