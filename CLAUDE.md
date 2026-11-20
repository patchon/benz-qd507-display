# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this directory is

Not a source tree. It holds a vendor firmware release for an automotive display
(QD507, Mercedes-Benz in-cell panel, "S7" variant, QA build, 2026-02-05, v2.0.65),
originally shipped as `QD507-Benz-incell-S7-QA-2026.02.05-v2.0.65.zip`. There is
nothing to build, lint or test. Work here is firmware analysis and patching:
unpacking and inspecting the images, and USB scripts that run on the display.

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
hotplug handler, so do the work in a background subshell and exit at once.
Scripts live in `usb/` (`usb/phase1-diag/` = read-only log collection).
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
