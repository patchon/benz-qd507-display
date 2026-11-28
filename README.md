# Two-phone Android Auto on the QD507 Mercedes display 📱📱🚗

The QD507 is an aftermarket CarPlay / Android Auto display for Mercedes-Benz
cars. Out of the box it can only ever run Android Auto with **one** phone: the
one that connected most recently. A second phone in the car is left waiting,
and there is no menu to pick it.

This repository documents how we reverse-engineered the display's firmware,
found out why, and fixed it with **two small changes in one library** (the first
attempt was a single byte). With the patch, tapping the Android Auto icon while
two phones are present opens a phone chooser, and picking the other phone
switches to it in about 7 seconds.

> [!CAUTION]
> **<ins>This can permanently break your display.</ins>** The permanent install
> writes to the display's flash memory. A wrong image, a different firmware
> version or a power cut at the wrong moment can leave you with a screen that
> no longer starts. Nobody will repair that under warranty. We did this on one
> unit, ours. Read [the risks](#risks-read-this-before-you-touch-anything)
> before you do anything, and try the [reversible route](#part-2--try-it-without-flashing-reversible)
> first.

**Status:** installed and working on our car (since 2026-11-24). Switching between two phones,
going back to the active phone through the chooser, and the single-phone case
all behave as described below. An earlier one-byte version of the patch had a
bug with a single phone ([details](#the-first-attempt-and-its-bug)); the patch
described here replaced it.

## Contents

- [The problem](#the-problem)
- [What we found](#what-we-found)
- [The fix](#the-fix)
- [What you get, and what you don't](#what-you-get-and-what-you-dont)
- [Risks](#risks-read-this-before-you-touch-anything) ⚠️
- [Step-by-step guide](#step-by-step-guide)
- [If something goes wrong](#if-something-goes-wrong)
- [Repository layout](#repository-layout)
- [Lessons from the road](#lessons-from-the-road)
- [Disclaimer](#disclaimer)

## The problem

Two people, two Android phones, one car. On the stock firmware:

| What you do | What the display does |
| --- | --- |
| Start the car with both phones | Only the phone that was connected **last time** comes up on Android Auto. The other one is never tried. |
| Connect the second phone from its own Bluetooth screen | The phone completes the Android Auto handshake and then says *"to continue, select Android Auto on your vehicle screen"*. The display stays on the first phone. |
| Tap the Android Auto icon on the display | It goes back to the first phone. No choice is offered. |
| Look for a device list in the menus | There isn't one. |

The only way to switch was to turn off Bluetooth on the first phone and wait for
the display to pick up the other one. That works, but it is not something you
want to do at every change of driver.

## What we found

The display is a Sunplus SoC running ARM Linux with a Qt application called
`Launcher`. Android Auto lives in a plugin, `libandroidautomodule.so`, on a
read-only application partition called `spapp`.

The surprising part: **the firmware already contains everything needed.**

- A phone chooser popup (`ComDeviceSelect`, titled "Devicelist").
- Working code to switch phones (`changeAADeviceConnectState`: exit the current
  phone, wait a second, activate the other).

They are simply never reached.

### Why the stock firmware never shows the chooser

When you tap the Android Auto icon, the home screen asks the plugin one question
(`getAADevActivitedState`) and acts on the answer:

| Answer | Meaning | Home screen does |
| --- | --- | --- |
| `0` | a phone is already active | opens that phone's Android Auto screen |
| `2` | no phone is active, and two or more are online | **shows the chooser** |
| `4` | handled (for example: one phone online, now being started) | nothing; Android Auto appears by itself once the phone is up |

So the stock firmware *can* show the chooser, but only in one situation: two or
more phones are online **and none of them is active**. Two other pieces of the
same firmware make sure that situation practically never exists:

1. **The question is asked in the wrong order.** The function first checks
   whether a phone is active. If one is, it answers `0` straight away and never
   gets to counting the phones. A second phone that is connected and waiting
   makes no difference to the answer.
2. **A phone is always active.** As soon as a wireless phone connects and
   nothing is active, the plugin starts it on its own. This auto-start is on by
   default and no menu turns it off. By the time you could tap the icon, the
   first phone is already running.

Each rule is reasonable by itself. Together they cancel the chooser out: it
needs "nobody active", and the auto-start removes "nobody active" within
seconds of the first phone arriving. In all our runs on stock firmware,
with two and with three phones in the car, the chooser never appeared once.

There is a second way in, and it is closed too. The firmware has a device-list
screen (in `libdevice.so`) that calls the same switch code. No menu entry leads
to it.

Our guess is that this is an unfinished feature, not a decision: the popup, the
switch and the device list were all written and shipped, and the last step of
connecting them to something the driver can reach was never done.

```mermaid
flowchart TD
    tap["Tap the Android Auto icon"] --> active{"Is a phone already active?"}
    active -- "no" --> count{"How many phones are online?"}
    active -- "yes (stock)" --> back["Return 0: back to the active phone"]
    active -- "yes (patched)" --> count
    count -- "one" --> single["Start that phone"]
    count -- "two or more" --> chooser["Return 2: show the chooser 🎉"]
```

## The fix

There are two changes, both in `libandroidautomodule.so`.

### 1. Offer the chooser when two phones are online

In the "a phone is already active" case the stock code writes a debug message
and returns `0`. We replaced the start of that debug message with a check of how
many phones are online: with two or more, continue into the existing size-based
logic (which answers `2`, the chooser); otherwise return `0` exactly as before.

```
libandroidautomodule.so, AndroidAutoModuleImpl::getAADevActivitedState()
r9 = number of phones online

stock    27a22: d1ee       bne   0x27a02   ; no phone active: size-based logic
         27a24: ...        log "device is activited", then return 0

patched  27a22: d1ee       bne   0x27a02   ; unchanged
         27a24: f1b9 0f01  cmp.w r9, #1
         27a28: dceb       bgt   0x27a02   ; two or more online: size-based logic
         27a2a: 2400       movs  r4, #0    ; otherwise return 0, as stock
         27a2c: e0e2       b     0x27bf4
         27a2e: de00 (x11) udf   #0        ; padding, never reached
```

So the **only** situation that behaves differently from stock is "a phone is
active and two or more are online". The function is only called when the
Android Auto icon is tapped, so nothing else in the system changes behaviour.

### 2. Tapping the active phone takes you back to it

The chooser hands the tapped phone to `changeAADeviceConnectState()`. The vendor
wrote that as a toggle: another phone means "switch to it", the phone that is
already active means "end its session". That made sense for the vendor's own
device list. With change 1 it is a trap, because the chooser is now also how you
get *back* to Android Auto when two phones are online: you tap your phone and
the session ends.

We replaced the "end the session" call with the call the module itself makes
when a session has come up, which starts the Android Auto screen:

```
AndroidAutoModuleImpl::changeAADeviceConnectState(), tapped phone == active phone

stock    25dee: ...        pAaInstance->exit(1)          ; end the session

patched  25dee: 2201       movs  r2, #1
         25df0: 4611       mov   r1, r2
         25df2: 4650       mov   r0, r10                 ; this
         25df4: f7f2 ebda  blx   ruleTriggerActivity     ; "Start androidauto Activity"
         25df8: 2000       movs  r0, #0                  ; report success
         25dfa: bf00       nop
```

### Checksums and the flash footprint

| File | md5 |
| --- | --- |
| stock `libandroidautomodule.so` | `d2668402ca1e3fad802edad60fcfc6dd` |
| patched `libandroidautomodule.so` | `784159915baf0b71ad91bdb9be12044a` |
| stock `spapp` partition image | `c86f4ed48fe6a56cc623543a51eab7c2` |
| patched `spapp` partition image | `e271c4462fb9cd4c63af6ac8505476e3` |

**Why the `udf` padding?** The application partition is a compressed file
system, and both changes sit in the same 32 KiB piece of the library. If that
piece compresses to even one byte more or less than before, everything stored
after it moves, and installing it rewrites 9 flash blocks, including the file
system's header. The bytes right after each change are unreachable leftovers of
old debug messages, so they are free to change. Filling them with `udf #0`
(an instruction that traps if it is ever executed), eleven after the first
change and one after the second, brings the compressed size back to exactly the
stock size. A test checks this.

The result: the patched `spapp` image differs from stock only inside one 128 KiB
flash erase block (block 155 of 163). That is the only block the install
rewrites.

### The first attempt and its bug

The first version was as small as a patch gets: one byte, turning the `bne` at
`0x27a22` into an unconditional branch, so that *every* "a phone is active" case
went into the size-based logic. Switching between two phones worked, and that
version is what we flashed first.

It broke something we had not tested. With a **single** phone, after leaving
Android Auto for the display's own home screen, tapping the icon did nothing.
The size-based logic answers `4` ("handled, do nothing") for one phone, because
it assumes that phone is being started. The stock code answered `0` ("open its
screen"). The corrected patch above keeps the stock answer for that case.

The lesson is in the testing: we verified what the patch was *for* and not what
it might have changed for everyone else.

### The detour that cost us the most time

Before flashing anything, we loaded the patched library from a USB stick and
restarted the `Launcher` so it would pick it up. The chooser appeared, but
picking a phone failed every time with `take activation source fail!`. We spent
a long time suspecting the firmware's switch logic.

It was our own restart. A daemon called `resourcemanager` hands out the screen,
the audio and an "Activation" resource to the Launcher. If the Launcher dies
while holding one, the daemon marks that resource as broken and never clears the
mark until it is restarted itself. Every restart we did left the new Launcher
unable to take over.

Restarting `resourcemanager` together with the Launcher fixed it, and the stock
switch code worked first time. The reversible route below does exactly that.

## What you get, and what you don't

✅ With two phones online, tapping the Android Auto icon on the display's home
screen opens the chooser. Pick a phone and it takes over (about 7 seconds from
tap to picture the first time, a couple of seconds switching back in our test).

✅ With one phone online, the icon behaves as stock: it takes you back into
Android Auto.

✅ Tapping the phone that is already active takes you back to its Android Auto
screen. (Stock ended the session.)

What the patch does **not** change:

- **The second phone still has to connect by itself.** At start-up only the most
  recently used phone reconnects. The other must connect from the phone side
  (tap the car in the phone's Bluetooth list, or a phone-side auto-connect
  setting). The display cannot pull a phone in; we tried, and the phones do not
  answer.
- **The chooser can no longer end a session.** To disconnect a phone, do it from
  the phone.
- **The chooser only opens from the home-screen icon.** It does not pop up by
  itself when the second phone arrives.
- **A vendor firmware update removes the patch.** A different firmware version
  needs the patch re-made against its own library.
- We tested wireless Android Auto with Android phones. CarPlay is untouched and
  untested.

## Risks: read this before you touch anything

> [!CAUTION]
> ⚠️ **<ins>If the flashing step goes wrong, the display may not start any
> more.</ins>** There is no "undo" button on a display that does not boot. We
> have a recovery plan (below), but we have never had to use it, so it is
> untested where it matters most.

What can go wrong, most serious first:

1. **Your display runs different firmware than ours.** The flashing code checks
   that the *image file* is the right one. It does **not** check what is
   currently on *your display*. Writing our image onto a display with another
   firmware version replaces its whole application partition with one that may
   not match the rest of the system. The likely result is a display stuck in a
   reboot loop. Step 3.2 exists to rule this out. **Do not skip it.**
2. **Power is cut during the write.** The flash block is erased and rewritten in
   place. If power drops in that window (well under a second for one block, but
   not zero), part of the application partition is blank.
3. **Flash wear or a bad block.** Our unit had zero bad blocks. Yours may not.
4. **You are working inside a car.** Do all of this parked, engine running or a
   charger attached so the voltage is stable, and never while driving.
5. **The remote shell is a root shell on the car's Wi-Fi hotspot.** It is
   protected by a token, and it only exists while the stick with the
   `remote_shell` file is plugged in. Take the stick out when you are done.

Things that are *not* touched: the bootloader, kernel, root filesystem and
settings partitions. Only `spapp` (the application partition) is written.

Also worth knowing: the display runs `/gemn_auto.sh` from **any** USB stick as
root, with no questions asked. That is the vendor's design, and it is what makes
all of this possible. It also means you should not plug unknown sticks into it.

**Scope of our testing:** one display, model QD507, Mercedes-Benz in-cell "S7"
variant, firmware `QD507-Benz-incell-S7-QA-2026.02.05-v2.0.65`, SPI-NAND storage.
Anything else is unknown territory.

## Step-by-step guide

The guide has three parts. Each part is useful on its own, and each is riskier
than the one before.

| Part | What it does | Writes to flash? | Undo |
| --- | --- | --- | --- |
| 1 | Build the patched library on your PC | no | delete the files |
| 2 | Load the patch from a USB stick for one drive | no | switch the car off and on |
| 3 | Install it permanently | **yes** | flash the stock image back |

### Part 1 — Build the patch on your PC

**1.1 Tools.** Linux or macOS with:

- Python 3, `7z`, `strings`, GNU `dd`
- `podman` or `docker` (for the test gate)
- `nc` (for the remote shell, part 3)
- squashfs-tools 4.6 or newer with LZO support (only for part 3)

On macOS: `brew install sevenzip coreutils squashfs`. The 7-Zip command is
`7zz` there and GNU dd is `gdd`; use those names in the commands below.

**1.2 Get the firmware.** You need the vendor's release zip for **exactly** this
version: `QD507-Benz-incell-S7-QA-2026.02.05-v2.0.65.zip`. It is the vendor's
property and is not in this repository. Ask your seller for it.

```sh
unzip QD507-Benz-incell-S7-QA-2026.02.05-v2.0.65.zip
cp QD507-Benz-incell-S7-QA-2026.02.05-v2.0.65/ISPBOOOT.BIN .
```

**1.3 Unpack it.** From the repository root:

```sh
mkdir -p extracted
# the flashing script embedded in the image tells us where each partition is
dd if=ISPBOOOT.BIN of=extracted/isp_script_emmc.img bs=4096 \
   iflag=skip_bytes,count_bytes skip=$((0x5852000)) count=$((0x8800))
strings -n 2 extracted/isp_script_emmc.img > extracted/isp_script_emmc.txt
# cut every partition out of the image
python3 -I tools/carve_isp.py ISPBOOOT.BIN extracted/isp_script_emmc.txt extracted/parts
# unpack the application partition
7z x -snld -oextracted/fs/spapp extracted/parts/spapp.img
```

Check that you have the same firmware we had:

```sh
md5sum extracted/parts/spapp.img        # macOS: md5 -q extracted/parts/spapp.img
# c86f4ed48fe6a56cc623543a51eab7c2
```

If the md5 differs, **stop**. Your firmware is a different build and this patch
is not made for it.

**1.4 Make the patched library.**

```sh
python3 -I usb/patches/make_chooser_patch.py
# wrote usb/patches/libandroidautomodule.so
#   0x27a22: ... -> ...
#   0x25dee: ... -> ...
md5sum usb/patches/libandroidautomodule.so
# 784159915baf0b71ad91bdb9be12044a
```

The script refuses to write anything if the bytes it is about to replace are
not exactly the stock ones.

**1.5 Run the tests.** The patch has its own tests (the instruction encodings,
the refusals, and that the patched block compresses to the stock size). The USB
script is tested inside BusyBox 1.29.3, the exact shell environment of the
display:

```sh
python3 -I usb/patches/test_make_chooser_patch.py
sh usb/test_busybox.sh    # exit status 0 = all pass
```

### Part 2 — Try it without flashing (reversible)

This loads the patch into memory for one drive. Nothing is written to the
display. Switching the car off and on brings back the stock behaviour. 👍

**2.1 Prepare a USB stick.** It must have a partition table and a FAT or exFAT
partition (a normal shop-bought stick is fine). Put these in its top folder:

| File on the stick | Where it comes from |
| --- | --- |
| `gemn_auto.sh` | `usb/phase1-diag/gemn_auto.sh` |
| `libandroidautomodule.so` | `usb/patches/libandroidautomodule.so` (from step 1.4) |
| `patch_chooser` | an empty file with exactly this name |

```sh
STICK=/path/to/your/stick
cp usb/phase1-diag/gemn_auto.sh usb/patches/libandroidautomodule.so "$STICK"/
: > "$STICK"/patch_chooser
```

**2.2 Plug the stick in, then start the car.** Between 10 and 15 seconds after
the display boots, the Launcher is restarted once so that it loads the patch.
Expect the screen to redraw.

**2.3 Test it.**

1. Wait for the first phone to come up on Android Auto.
2. On the second phone, open Bluetooth settings and tap the car.
3. On the display, go to the home screen and tap the Android Auto icon.
4. The chooser lists both phones. Tap the one that is **not** currently showing.
5. Leave Android Auto for the display's home screen, tap the icon, and this time
   tap the phone that **is** active. You should be back in its Android Auto.
6. Also test with a single phone: leave Android Auto for the display's home
   screen, tap the icon, and check that Android Auto opens again.

**2.4 Check the log** (optional). After the drive, the stick holds a folder
`aa_diag_run<N>_<date>/`. In `chooser_patch.txt` you should see
`resourcemanager restarted` and `Launcher <pid> up with patch`.

Good to know:

- The `patch_chooser` file is renamed to `patch_chooser.done` when it is used,
  so the patch loads once. Create the empty file again for another drive.
- With the stick in, the script also records diagnostics for 13 minutes. Those
  logs contain phone names, Bluetooth addresses and the hotspot password, and
  can contain names from your phone's contacts. Do not publish them. Keep the
  stick in until the car is off, so the stick's file system is not damaged.
- If the Launcher fails to start, the display's own watchdog reboots it, and it
  comes back stock.

If you are happy with a stick in the car, you can stop here. Part 3 is for
making it permanent.

### Part 3 — Install it permanently (flashing)

> [!CAUTION]
> **<ins>This is the step that can break the display.</ins>** Do part 2 first.
> If the chooser did not work from the stick, it will not work from flash
> either, and you will have taken the risk for nothing.

**3.1 Set up the remote shell.** You need a shell on the display to check what
is on its flash before you write to it.

```sh
mkdir -p usb/secrets
openssl rand -hex 16 > usb/secrets/remote_token     # never commit this
cp usb/secrets/remote_token "$STICK"/remote_token
: > "$STICK"/remote_shell
```

The stick must still hold `gemn_auto.sh` from part 2. Start the car with the
stick in, then join your laptop's Wi-Fi to the display's own hotspot (the
network your phone uses for wireless Android Auto, named `CAR-WiFi-xxxx`). We
read its password from the logcat files of an earlier stick run: the display
sends it to the phone during the Android Auto handshake.

```sh
sh usb/phase1-diag/remote.sh 'id; cat /proc/mtd'
```

You should get `uid=0(root)` and the list of flash partitions. `mtd11` must be
the 27 MiB application partition with 128 KiB erase blocks (`erasesize`
`00020000`). If it is not, **stop**: your display's layout differs from ours.

> The remote-shell commands in this part are written from our notes of the
> session, not copied from a transcript. Read each one before you run it.

**3.2 Check that your display holds the stock image. Do not skip this.**

```sh
sh usb/phase1-diag/remote.sh 'head -c 21340160 /dev/mtdblock11 | md5sum'
# c86f4ed48fe6a56cc623543a51eab7c2
```

`21340160` is the size of `extracted/parts/spapp.img` in bytes. The md5 must be
the stock one from step 1.3. If it is anything else, **stop here**. Your display
runs different firmware, and flashing our image would overwrite its application
partition with the wrong one.

(`remote.sh` gives up on a command that prints nothing for 30 seconds. If that
happens, send the output to a file on the stick with `> /tmp/sp/mnt/sda1/md5.txt`
and read it with a second command.)

**3.3 Build the partition images.**

```sh
sh usb/patches/make_spapp_image.sh
# ok: usb/patches/spapp_patched.img (e271c446...), usb/patches/spapp_stock.img (c86f4ed4...)
```

The script protects you in two ways. It first rebuilds the *unmodified* image
and requires the result to be byte-for-byte identical to stock, which proves the
build settings are right. Then it requires the patched image to have the exact
md5 listed above.

**3.4 Put both images on the stick.** Copy the stock image too. It is your way
back.

```sh
cp usb/patches/spapp_patched.img usb/patches/spapp_stock.img "$STICK"/
```

**3.5 Flash.** There are two ways. Both run the same code (`sync_blocks` in
`gemn_auto.sh`): compare the image with the flash block by block, rewrite only
the blocks that differ, and read each one back from the flash to verify it.

*Option A, the stick flag.* Create an empty file `flash_spapp` on the stick and
start the car with the stick in.

```sh
: > "$STICK"/flash_spapp
```

About 10 seconds after boot the script checks the image's md5, writes, verifies
and reboots the display by itself. Afterwards `aa_diag_run<N>_*/spapp.txt` on
the stick should contain these lines (each followed by a time stamp):

```
block 155 written
1 blocks written, 163 checked
verified, rebooting
```

> [!IMPORTANT]
> Honest status: option A is unit-tested on a PC but has **not** been run on a
> car. We flashed ours with option B, both the first version of the patch and
> the one described here.

*Option B, by hand over the remote shell.* This is what we did:

1. Checked the md5 of both images on the display (`md5sum /tmp/sp/mnt/sda1/spapp_patched.img`).
2. Loaded the script's functions into the shell (`GEMN_LIB=1 . /tmp/sp/mnt/sda1/gemn_auto.sh`).
3. Did a dry run with `block_matches` over every block. Only block 155 differed.
   Mind the last block: the image is 162 full 128 KiB blocks plus 106496 bytes,
   so compare only those 106496 bytes of block 162, or it shows up as
   different. `sync_blocks` gets this right by itself.
4. Ran `sync_blocks /tmp/sp/mnt/sda1/spapp_patched.img /dev/mtdblock11 131072`.
5. Checked the result independently with
   `nanddump -s $((155*131072)) -l 131072` (not `-o`: in BusyBox that *adds*
   the out-of-band data) and with the md5 of the whole used region, as in 3.2.
6. Rebooted.

Whichever way you choose: **do not switch the car off while it is writing.**

**3.6 Verify.** Make sure there is no `patch_chooser` file on the stick (a
stick-loaded copy would hide what is on the flash). Leave the stick in, restart
the car and ask the display:

```sh
sh usb/phase1-diag/remote.sh '
md5sum /tmp/sp/application/lib/module/libandroidautomodule.so
grep libandroidautomodule /proc/$(pidof Launcher)/maps | grep r-xp
head -c 21340160 /dev/mtdblock11 | md5sum'
```

- The library's md5 is the patched one (`78415991...`).
- The Launcher maps the library from device `102:0b` (the flash partition), not
  from `00:xx` (a stick-loaded copy).
- The partition's md5 is the patched one (`e271c446...`).

Now take the stick out for good. Without it there is no remote shell and no
script running at boot. Then the real tests, the same three as in step 2.3:
switch to the other phone 🎉, go back to the active phone through the chooser,
and go back with a single phone.

**3.7 Going back to stock.** Put `gemn_auto.sh`, `spapp_stock.img` and an empty
file named `restore_spapp` on the stick and start the car. Same mechanism, same
checks, stock image. Do not put `flash_spapp` and `restore_spapp` on the stick
together.

## If something goes wrong

| Symptom | What to do |
| --- | --- |
| Part 2: no chooser, or Android Auto misbehaves | Switch the car off and on. Everything from part 2 lives in memory only. |
| `spapp.txt` says `md5 mismatch ... nothing written` | Nothing happened. The image on the stick is damaged or the wrong one. Copy it again and recreate the flag file. |
| `spapp.txt` says `VERIFY FAILED` | A block did not read back correctly. **Keep the display powered** and retry the write over the remote shell with `sync_blocks` (either image) before any restart. |
| Display reboots over and over after flashing | Use the `restore_spapp` stick from step 3.7. The USB script is started by the root file system, which we never touch, and it holds off the display's reboot watchdog while it writes. It was built for this case. It has never been tested in it. |
| Still dead | The vendor's own update procedure with `ISPBOOOT.BIN` rewrites every partition. We have not tried it. After that, it is a matter for the seller, or for someone with a serial cable and patience. |

## Repository layout

| Path | What it is |
| --- | --- |
| `usb/patches/make_chooser_patch.py` | Makes the patched library. |
| `usb/patches/test_make_chooser_patch.py` | Tests for the patch. |
| `usb/patches/make_spapp_image.sh` | Rebuilds the `spapp` partition image with the patched library. |
| `usb/phase1-diag/gemn_auto.sh` | The script the display runs from the stick: diagnostics, patch loading, flashing, remote shell. |
| `usb/phase1-diag/remote.sh` | PC-side client for the remote shell. |
| `usb/phase1-diag/test_gemn_auto.sh` | Tests for the stick script (unit tests plus a full run against stub tools). |
| `usb/test_busybox.sh` | Runs the tests inside BusyBox 1.29.3. The gate before any stick goes to the car. |
| `usb/patches/make_two_phone_config.sh` | An abandoned idea (make the display auto-connect two phones). Kept for the record; it does not work. |
| `tools/carve_isp.py` | Cuts the partitions out of `ISPBOOOT.BIN`. |
| `tools/dis.py`, `tools/xref.py` | Small disassembly helpers: one function, or "which function uses this log message". |
| `CLAUDE.md` | The full engineering notes: every run, every finding, addresses and offsets. |

The vendor's firmware, everything unpacked from it, the patched binaries, the
logs from the car and the remote-shell token are all deliberately kept out of
git.

Stick flag files understood by `gemn_auto.sh`:

| Flag file | Effect | Persistent? |
| --- | --- | --- |
| *(none)* | Read-only diagnostics for 13 minutes | no |
| `patch_chooser` | Load the patched library and restart the Launcher | no |
| `flash_spapp` | Write `spapp_patched.img` to flash, verify, reboot | **yes** |
| `restore_spapp` | Write `spapp_stock.img` to flash, verify, reboot | **yes** |
| `remote_shell` + `remote_token` | Root shell on the hotspot while the stick is in | no |
| `connect_second_phone`, `restart_launcher` | Experiments from the investigation | no |

## Lessons from the road

🛣️ Twenty-one logged runs in the car over four days. A few things we learned
the hard way, in case they save you a trip:

- **The fix is a handful of bytes. Finding it was not.** Most of the time went
  into seeing what the display does: getting logs out, then getting a shell in.
- **Test what you did not mean to change.** The one-byte version did its job and
  quietly broke the single-phone case. Nobody had tried it.
- **Our own tooling caused the hardest bug.** The failed phone switch was the
  restart method, not the firmware. When a fix "almost works", suspect the test
  rig as well.
- **Test in the target's shell.** One run was lost because BusyBox 1.29's `awk`
  reads `a (x)` as a function call. The tests passed on the laptop. They now run
  inside the same BusyBox the display has.
- **A live shell beats blind runs.** A stick run is 13 minutes of capture plus
  a walk to the car and back. The remote shell turned that into seconds.
- **The vendor did the hard part.** The chooser and the switch were written,
  shipped and never connected. We only opened the door. 🚪

## Disclaimer

This is a hobby project, shared as documentation of what worked on one car. It
comes with no warranty of any kind. If you follow it, you do so at your own
risk, including the risk of a display that no longer works.

It contains no vendor firmware. It is not affiliated with or endorsed by
Mercedes-Benz, Sunplus, Google or the display's manufacturer. Android Auto is a
trademark of Google LLC; CarPlay is a trademark of Apple Inc.
