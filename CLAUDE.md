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

**Status (2026-11-24): patch v2 is flashed and verified on the car. Done.**
The goal was to switch Android Auto between two phones. v1 (one byte, flashed
2026-11-23) switched phones but broke the single-phone "back to AA" tap. v2
fixes that and makes a tap on the active phone in the chooser return to AA
instead of ending the session. The owner tried v2 with `patch_chooser` on
2026-11-24 and all three cases under "Chooser patch (reference)" passed. It was
then flashed the same day (see "INSTALLED"). Nothing is left open.

`README.md` is the write-up for people: the problem, the fix and a how-to. It
was written ahead of the car test (owner's request, 2026-11-23); that test has
since passed, so it is now accurate. Keep it in step with this file. The
sections below are the working notes, oldest runs first; where an early run
guessed at a cause, the text now points at the confirmed one.

The git repo holds only our own work (`README.md`, `CLAUDE.md`, `tools/`, `usb/`). The two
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
7z x -snld -oextracted/fs/spapp extracted/parts/spapp.img
```

Replayed from the zip on 2026-11-23: `extracted/parts/spapp.img` is 21340160
bytes (163 erase blocks of 128 KiB), md5 `c86f4ed4…`.

Runtime mount points (from `rootfs/init.rc`): `spsdk` → `/usr/local`, `spapp` →
`/application`, `nvm` partition → `/media/flash/nvm` (persistent state: paired
lists, settings, runtime copies of configs). The image ships `nvm` empty.

`tools/dis.py LIB.so MANGLED_SYMBOL` disassembles one Thumb function with
`llvm-objdump` and resolves PIC string references (`ldr rX,[pc,#n]` + `add rX,pc`).
Setting keys are `SetupStrIdConst::*` globals reached through the GOT: resolve
them by matching `GOT base + literal` against `readelf -rW`.

`tools/xref.py LIB.so [REGEX]` maps every PIC string reference to its function,
which is the fastest way to find the code behind a log or UI message.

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
target). In stock firmware it is reached only from the `device` activity
(`libdevice.so`, no menu entry); with the chooser patch, also from the popup. The
home launcher refuses to open Bluetooth while a projection is active
(`HomeView::checkBtDevice`, "CarPlay/AndroidAuto/HiCar... is connected. Can't
enter Bluetooth"). AA's own Exit tile (video focus NATIVE) does hide AA
(`videoFocusRequestHandler` → `internalAndroidAutoHide`).

Phone-chooser popup: `ComDeviceSelect` ("Devicelist", `libcomviews`) via
`BaseControl::showDeviceSelectDialog(type, state)`; shown only for state 2. Opened
when the home-screen AA icon is tapped (`HomeView::checkAAIsConnected` → SysEvent 6
→ `AndroidAutoModuleImpl::getAADevActivitedState`: 0 = a phone is active, 2 = ≥2
online and none active, 4 = handled/auto-started the single phone; the patch
makes it 2 whenever ≥2 are online). In stock firmware it is rarely seen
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
binder queries. It is read-only unless the stick holds a flag file. Each flag
opts in to one active step and is renamed to `.done` first:
- `connect_second_phone`: 150 s in, ask `bluetooth_server` to connect the other
  paired phone (`second_phone_test`).
- `restart_launcher`: 360 s in, restart the Launcher with unchanged library
  copies bind-mounted (`restart_test`, a self-test of the patch loop).
- `patch_chooser`: at boot, bind-mount the patched `libandroidautomodule.so`
  from the stick (which must hold it) and restart the Launcher
  (`load_chooser_patch`). Gone at the next power cycle. Log: `chooser_patch.txt`.
- `flash_spapp` / `restore_spapp`: at boot, write the patched / stock `spapp`
  image (see "INSTALLED").
- `remote_shell` (see "Remote shell") is the exception: it is not renamed.
Logging: default config sends logs to UART only; AA service, `libspandroidauto`
(inside Launcher) and BT service log to logcat (`/usr/local/bin/logcat`), but the
Qt modules' qDebug goes to the console, not logcat.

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
2. **Second phone: not answered by this run** (no logcat; the 9 s snapshot came
   before any phone connected). Answered later: runs 7 and 8 and the live
   sessions. At 9 s `aa_manager_service`, `bluetooth_server`, 2× `gocsdk`,
   `hostapd /media/flash/nvm/softap.conf` and `udhcpd` (wlan0) were already
   running.
3. **Boot race: not answered by this run** either. Run 8 settled it: the most
   recently connected phone wins.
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
   - **Restart method:** `restart_launcher` in `usb/phase1-diag/gemn_auto.sh`.
     1. Keep the placeholder `/tmp/aa_patch/Launcher/sleep 600` (a symlink to
        busybox) alive, and check that `pgrep Launcher` lists it.
     2. Stop the old Launcher.
     3. Restart `resourcemanager` (`restart_resourcemanager`). Without this the
        new Launcher cannot take its resources: no AA, no phone switch (see
        "ROOT CAUSE").
     4. Start the new Launcher directly, with the old one's environment and
        argv (from `/proc`), so its console output goes to a file.
     5. Kill the placeholder 5 s later. If the new Launcher then dies,
        devicewatcher reboots the display, which is a free recovery.
     6. Stop the old session's `aa_accessory_service`. Otherwise it outlives the
        Launcher and the phone hangs on "connecting" (runs 2 and 5).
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
- **AA did not come back after the restart.** Cause found later: the restart
  left `resourcemanager` refusing the Launcher's resources (see "ROOT CAUSE").
  What it looks like in the logs:
  - `aa_accessory_service` (the per-session process holding the phone's TCP
    session) survived. It logged `client died,pid[...]`, then
    `send notify fail:notifier missing!!!` on every event.
  - Tapping AA gave `aa is not connected` / `take activation source fail!`.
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
  come back, for the reason in "ROOT CAUSE".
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
  - `gemn_auto.sh` polls every paired phone's state each minute
    (`bt_state.txt`); every call's raw reply goes to `binder_calls.txt`.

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
- **Restart:** worked a third time. AA again did not come back ("ROOT CAUSE").
- **Phone B over AA (run 7):**
  - At 9:44 the screen's BT device list connected phone B (`btSrv_connect`
    profiles 2, 0, 3).
  - Phone B opened the AA RFCOMM and did the version exchange (9:57, retried
    10:50).
  - `aa_manager_service` stopped there (no Wi-Fi info, no start): the second
    phone is left pending, as in the live sessions.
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
- **Restart mid-session → black screen.** When the restart test fired while AA
  was live, pressing AA afterwards showed a black screen. Cause: the restart
  without a `resourcemanager` restart ("ROOT CAUSE"). A power cycle fully clears
  it (bind mounts, restarted Launcher, our changes).
- **Caveat for unattended runs:** the automated stick steps and a live session
  will collide (both drive the same services). Use one or the other, not both.

## Live session 2 (2026-11-22, three phones): config is a dead end

Tested over the remote shell, fresh boot, three phones paired.

- **Runtime auto-connect is off** (`AutoConnType=0`, `AutoConnectDeviceNum=1`),
  yet the most recent phone still connected. Phones connect by **reconnecting
  themselves**, not because the car dials them. The other two did not.
- **The car cannot pull a phone in.** `btSrv_connect` (code 15) to both idle
  phones, profiles 2/0/3, got no response (logged, no RFCOMM, state stays 0), in
  two separate sessions. `AutoConnType=1` (auto-connect all bonded) uses the
  same outgoing connect, so a config change cannot make idle phones connect.
  **Abandoned.** `usb/patches/make_two_phone_config.sh` is what is left of that
  idea; it was never loaded on the car. A second phone has to connect from the
  phone side (its Bluetooth screen, or a phone-side auto-connect setting).
- There is no device list anywhere in the stock menus, although the switch code
  (`changeAADeviceConnectState`) exists. Hence the chooser patch.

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

## INSTALLED: chooser patch flashed to spapp (v1 2026-11-23, v2 2026-11-24)

**What is on the car is patch v2** (lib md5 `78415991…`, image md5
`e271c446…`). It replaced v1 (lib `5bd1e8b9…`, image `b015cc32…`); v1 → v2 and
stock → v2 both differ only inside erase block 155 (4760 bytes).

**v2 flash (2026-11-24, live, remote shell, same method as v1 below):** stick
image, `gemn_auto.sh` (`355c5247…`) and stock rollback image md5-checked on the
display; flash region was `b015cc32…` (v1); dry run: only block 155 differs;
detached `sync_blocks` → `block 155 written`, `1 blocks written, 163 checked`;
region read back with caches dropped = `e271c446…`; `nanddump` of block 155 =
image block 155 (`27a163c0…`). After reboot: Launcher pid 717 maps the lib from
`102:0b`, lib md5 `78415991…`, no `aa_patch` mounts.
- **Gotcha:** the image is 21340160 bytes = 162 full blocks + 106496, not 163
  full blocks. A hand-written dry run that compares all 131072 bytes of block
  162 reports it as different (the extra 24576 bytes are partition space past
  the image). `sync_blocks` uses the short length; a manual loop must too.

The v1 install, as verified then; the v1 numbers here are history. The car runs
the patch from flash; no stick, no restart needed. Verified
on the car after a reboot (run 21): the original Launcher (pid 717) maps
`libandroidautomodule.so` from `102:0b` (blockrom11) with the patched md5, no
bind mounts, no resource exceptions, and the chooser switched Pixel 11 → Pixel 9
→ Pixel 11 (`switchDevice` at 1:34 and 1:46).

- **Image:** `sh usb/patches/make_spapp_image.sh` → `usb/patches/spapp_patched.img`
  (v1 md5 `b015cc32…`; stock `spapp_stock.img` md5 `c86f4ed4…`, both gitignored).
  It dumps stock with `unsquashfs -pf`, swaps the lib bytes in the dump, rebuilds
  with the stock options (lzo1x_999 level 9, 32 KiB blocks, no exports,
  mkfs-time 1770262022). Check: the unmodified dump rebuilds to stock byte for byte.
  The v1 image differs from stock in 2 bytes, inside one erase block (155).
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
id). The permanent install followed the same day (see "INSTALLED"). Tapping the
active phone exited AA (stock behaviour); v2 makes it return to AA instead.

## ROOT CAUSE (2026-11-23): every restart poisons resourcemanager

`take activation source fail`, AA not coming back after a restart (runs 2, 5, 7)
and the black AA screen are all **one bug in our restart method**, not in the
firmware's switch logic. Earlier notes blamed a handoff race in the switch and
the chooser's row→id mapping; both were wrong and have been removed.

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
  take by the new Launcher's pid fails. An early restart at 12.9 s (run 11)
  came after both takes, so it was poisoned too. Pixel 11 still came up at boot,
  presumably through a path that skips `take()` (the switch path cannot).
- **Fix (verified on the car, run 18):** `restart_launcher` now calls
  `restart_resourcemanager` between stopping the old Launcher and starting the new
  one: `setprop ctl.stop resourcemanager`, wait for `init.svc.resourcemanager=stopped`,
  `ctl.start`, wait for `running` and for `service check ResourceManager` to
  report it found. If that fails it logs the failure and starts the Launcher
  anyway (if the Launcher then dies, devicewatcher reboots the display).
  Unit-tested against a stub init under BusyBox 1.29.3, dash and macOS sh.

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
1 s sleep is enough once `take()` can succeed (run 18).

**The chooser's side** (`libcomviews.so`, stock, correct): the popup is
`ComDeviceSelect(QStringList devices, type, ...)`. A tap goes to
`ComDeviceSelect::itemClied(QModelIndex)`, which reads the row's device id, logs
`[ComDialog] usr selects id <id>` and calls `changeAADeviceConnectState(id)`.
`refreshDeiviceList(activeId, QHash<id,name>)` builds the list and knows the
active id; `indexOfDevId(id)` maps id↔row. `DeviceControl` in `libdevice.so`
(the device activity, which has no menu entry) drives the same switch
(`changeAADeviceConnectState` @0x18b24).

**Switching without the patch:** put phone A in flight mode and keep it there
until phone B has connected and is up on AA; the display auto-activates the
single remaining phone. Flight mode is how the owner does it (2026-11-29), and
the README says the same.

## Chooser patch (reference)

`usb/patches/make_chooser_patch.py` (tests: `test_make_chooser_patch.py`) makes
the chooser appear with two phones. It patches one function in
`libandroidautomodule.so`.

- `AndroidAutoModuleImpl::getAADevActivitedState()` @0x27918 returns the state the
  home screen acts on when AA is tapped. It is only called on the AA-icon tap
  (SysEvent 6), so the patch only affects tapping AA.
- `HomeView::checkAAIsConnected` passes the state to
  `BaseControl::showDeviceSelectDialog` (`libcomviews.so.1.0.0`, `tbb` on the
  state at 0x41e10a2c): 0 → open the `androidauto` activity, 1 → close it,
  2 → chooser, 3 → close the chooser, 4 → log `do nothing!`.
- The function, with r9 = `AOADeviceManager::size()` (phones online) and the
  active phone's name from `getCurActivatedMD()`:
  - Name is neither `"NULL"` nor empty (a phone is active): log `device is
    activited`, return 0. This is the block at 0x27a24.
  - Otherwise 0x27a02: if `this+0x90 == 4`, call `this+0x40`→vfn 0x60 and
    return 4. Else size==1: `internalActivateRequest(front, 1)` +
    `requestDialog(...)`, return 4. Size > 1: log `more than one device and not
    activite`, return 2. Else return 4.

**v1 (flashed 2026-11-23, one byte):** 0x27a22 `bne 0x27a02` (`d1 ee`) → `b
0x27a02` (`e7 ee`). Every active case went to 0x27a02. Verified on the car (runs
18 and 21): two phones → chooser, switching both ways. **Bug** (owner report the
same day, confirmed by disassembly, no car log): with one phone active and AA
hidden (AA's Exit tile), tapping the AA icon did nothing, because size==1 at
0x27a02 returns 4 (`internalActivateRequest` is a no-op for an active phone:
`Activation resource is already take`). Stock returned 0 there.

**v2 (current scripts, two sites; flashed 2026-11-24).**

Site 1, `getAADevActivitedState`, 0x27a22 stays stock:

```
27a24: f1b9 0f01   cmp.w r9, #1
27a28: dceb        bgt   0x27a02     ; >= 2 online: the v1 route -> chooser
27a2a: 2400        movs  r4, #0      ; otherwise return 0, as stock
27a2c: e0e2        b     0x27bf4     ; function exit
27a2e: de00 x11    udf   #0          ; padding in unreachable code
```

- Behaviour = stock everywhere except "a phone is active and >= 2 online", where
  it is exactly the v1 path that runs 18 and 21 tested. The `device is activited`
  debug line is gone.
- Nothing else branches into 0x27a24..0x27a48 (checked), so 0x27a2e..0x27a49
  and the log's tail at 0x27c4c are dead code.

Site 2, `changeAADeviceConnectState` @0x25b08, the "tapped id == active id"
branch (owner report 2026-11-23: tapping the active phone ended AA and left the
"turn on Android Auto" guide). Stock at 0x25dee is `pAaInstance->vfn[0xc8](1)`
(exit), then `cmp r0,#0; beq.w 0x25fa4` (return 0), else an error log.

```
25dee: 2201        movs  r2, #1      ; RuleReason 1
25df0: 4611        mov   r1, r2      ; start = true
25df2: 4650        mov   r0, r10     ; this (r10 is set once, in the prologue)
25df4: f7f2 ebda   blx   0x185ac     ; ruleTriggerActivity@plt
25df8: 2000        movs  r0, #0
25dfa: bf00        nop
25dfc: 2800        cmp   r0, #0      ; stock: beq.w 0x25fa4 -> return 0
25e02: de00        udf   #0          ; the error log, now dead
```

- `ruleTriggerActivity(bool start, RuleReason)` @0x2bc55 logs `Start androidauto
  Activity` / `Stop androidauto Activity` and fires an `ImplicitSource`
  ("androidauto") through `ImplicitRuleTrigger`. Callers: `activatedSuccess()`
  and `internalVppRequest` with (true, 1); `internalAndroidautoShow()` with
  (true, 5) ("auto Show androidAuto when native call end");
  `internalAndroidAutoHide` with (false, 2). Reason 1 also sets
  `mCurState+0xe8`, which nothing in this lib reads. The patch uses the
  `activatedSuccess()` form because that path runs at every session start.
- **Confirmed on the car (2026-11-24, case 2 below):** starting the activity
  this way while the session is active but hidden brings AA back like the stock
  icon tap does (that one goes through `ActivityManager` in
  `showDeviceSelectDialog` state 0).
- The log line before the call still says `AA try to exit Device Name`.
- Side effects: nothing in the UI can end a session any more through this
  function (also `DeviceControl` in `libdevice.so`, which has no menu entry).
  Disconnect from the phone.
- Nothing branches into 0x25dee..0x25e56 (checked).

Both sites:

- **The padding keeps the flash write to one block.** Both sites are in the
  lib's 32 KiB squashfs block at 0x20000 (stock: 22557 bytes with lzo1x_999
  level 9). One byte more or less and everything after it shifts: the image
  then differs in 9 erase blocks (0 and 155–162; seen with site 1 unpadded).
  11 `udf #0` after site 1 and 1 after site 2 give 22557 again; the search was
  over both counts and five equivalent orderings of the site 2 code. A unit
  test checks the length through liblzo2 (ctypes). If a code byte changes, redo
  the search.
- md5: lib `784159915baf0b71ad91bdb9be12044a`, image
  `e271c4462fb9cd4c63af6ac8505476e3` (pinned in `make_spapp_image.sh` and as
  `SPAPP_PATCHED_MD5` in `gemn_auto.sh`). The lib read back out of the image
  with `unsquashfs` equals the patched lib.
- **Car test, three cases, all passed** (owner, `patch_chooser` trial,
  2026-11-24; no car log kept in the repo): (1) two phones, AA icon → chooser →
  other phone switches; (2) two phones, leave AA (Exit tile), AA icon → chooser
  → active phone → back in AA, session not ended; (3) one phone, leave AA, AA
  icon → back in AA.
- The owner sees an icon next to the active phone in the chooser, so the active
  row is marked (probably `ComDeviceSelect::setLightDevice`, which the home
  screen lib imports; not traced).

**Loading it without flashing:** the `patch_chooser` stick flag
(`load_chooser_patch`). By hand over the remote shell it is the same thing:
copy the lib to tmpfs, `mount -o bind` it over
`/tmp/sp/application/lib/module/libandroidautomodule.so`, then
`restart_launcher`. A reboot reverts it.

**Function map** (`libandroidautomodule.so`, `AndroidAutoModuleImpl::`):
`getAADevActivitedState()` @0x27918, `attached()` @0x2b504 (decision point for a
new attach), `internalActivateRequest()` @0x24ea0, `changeAADeviceConnectState()`
@0x25b08, `setAutoActiveWifiAAMode(bool)` @0x24e08 (the auto-activate-one-
wireless-phone flag). `AndroidAutoModule::sendAADeviceActiviteStateSignal(QString,
SelectDialogState)` is an existing signal carrying a chooser state; the patch
did not need it.

## Tooling on this machine

The tools need `readelf`, `nm`, `llvm-objdump`, `7z` and Python 3. On the Linux
box all are installed. On macOS, Apple's `nm`/`objdump` are not enough: install
`brew install llvm binutils sevenzip coreutils` and put the llvm and binutils
`bin` directories on `PATH` (for `llvm-objdump`, `readelf`, GNU-style `nm -D`).
Homebrew's 7-Zip command is `7zz`, and the extraction `dd` lines need GNU dd
(`gdd` from coreutils) because macOS `dd` has no `iflag=skip_bytes`.
On macOS, before using the RE tools:
`export PATH="/opt/homebrew/opt/binutils/bin:/opt/homebrew/opt/llvm/bin:$PATH"`

`usb/patches/make_spapp_image.sh` needs squashfs-tools >= 4.6 with lzo
(`unsquashfs -pf`, `mksquashfs`). Installed on the Linux box on 2026-11-23
(`dnf install squashfs-tools`, 4.7.4); it rebuilds stock and the flashed v1
image byte for byte. `binwalk`, `mkimage` and `dumpimage` are not installed
there. Use `xxd`, `strings`, `dd` and short Python
scripts to parse headers and carve out partitions. If extraction needs a missing
tool, ask before installing it.
