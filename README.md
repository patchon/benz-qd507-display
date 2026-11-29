# QD507 Mercedes display - Multiple phones fix

*Beep boop: vibe-coded, reverse-engineered and executed by Claude* 🤖 🚀

The QD507 is a Chinese aftermarket Android Auto / CarPlay display for Mercedes-Benz
cars. Out of the box it has an **annoying bug**: it only offers Android
Auto to the phone that was most recently connected. A second phone in the car is left
waiting, and there is no menu or option to select it manually.

It is more frustrating than it sounds, because disconnecting the first phone
is not that easy. You basically have to put it in flight mode and leave it there
until the second phone has connected and Android Auto is running on it instead.
It may seem trivial, but it gets really annoying when you have to do it
often 😫

This repository documents the process of how Claude reverse-engineered the display's
firmware, found out why it did not work as intended *(because it was actually
supposed to work)*, and fixed it with two small changes in one library. With the patch,
tapping the Android Auto icon while two phones are present opens a phone chooser,
and picking the other phone actually switches to it as intended.

> [!CAUTION]
> **This can permanently break your display.** The permanent install
> writes to the display's flash memory. A wrong image, a different firmware
> version or a power cut at the wrong moment can leave you with a screen that
> no longer starts. Read [the risks](#risks-read-this-before-you-touch-anything)
> before you do anything, and try the [reversible route](#part-2--try-it-without-flashing-reversible)
> first.
>
> This has **only** been tested on **one display**, model QD507, Mercedes-Benz in-cell "S7"
> variant, firmware `QD507-Benz-incell-S7-QA-2026.02.05-v2.0.65`, SPI-NAND storage.
>
> Anything else is unknown territory.
>
> You have been warned. :warning:

## The problem

The original stock firmware behaves as in the table below:

| Scenario | What the display does |
| --- | --- |
| Start the car with multiple phones | Only the phone that was connected **last time** comes up on Android Auto. The other one is never tried. |
| Connect a second phone from its own Bluetooth screen | The phone completes the Android Auto handshake and then says *"to continue, select Android Auto on your vehicle screen"*. The display stays on the first phone. |
| Tap the Android Auto icon on the display | It goes back to the first phone. No choice is offered. |

The only way to switch is to put the *primary phone* in flight mode and leave
it there until the *second phone* has connected and Android Auto is running on
it instead. It sort of works, but it is a hassle, and not something you want to
do at every change of driver.

## Findings

The display is a Sunplus SoC running ARM Linux with a Qt application called
`Launcher`. Android Auto lives in a plugin, `libandroidautomodule.so`, on a
read-only application partition called `spapp`.

The firmware already contains everything needed *(which suggests that stock
behaviour is a bug rather than something the vendor didn't think of)*.

- A phone chooser popup (`ComDeviceSelect`, titled "Devicelist").
- Working code to switch phones (`changeAADeviceConnectState`: exit the current
  phone, wait a second, activate the other).

However, they are simply never reached.

### Why stock firmware never shows the chooser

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
seconds of the first phone arriving.

There seems to be a second way in, but it is unclear how it is meant to be
used: the firmware has a device-list screen (in `libdevice.so`) that calls the
same switch code, but no menu entry leads to it.

```mermaid
flowchart TD
    tap["Tap the Android Auto icon"] --> active{"Is a phone already active?"}
    active -- "no" --> count{"How many phones are online?"}
    active -- "yes (stock)" --> back["Return 0: back to the active phone"]
    active -- "yes (patched)" --> many{"Two or more online?"}
    many -- "no" --> back
    many -- "yes" --> chooser
    count -- "one" --> single["Start that phone"]
    count -- "two or more" --> chooser["Return 2: show the chooser"]
```

## The fix

There are two changes, both in `libandroidautomodule.so`.

### 1. Offer the chooser when two phones are online

In the "a phone is already active" case the stock code writes a debug message
and returns `0`. Claude replaced the start of that debug message with a check of how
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
device list. With [change 1](#1-offer-the-chooser-when-two-phones-are-online) it is a trap, because the chooser is now also how you
get *back* to Android Auto when two phones are online: you tap your phone and
the session ends.

Claude replaced the "end the session" call with the call the module itself makes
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

> [!NOTE]
> **Why the `udf` padding?** The application partition is a compressed file
> system, and both changes sit in the same 32 KiB piece of the library. If that
> piece compresses to even one byte more or less than before, everything stored
> after it moves, and installing it rewrites 9 flash blocks, including the file
> system's header. The bytes right after each change are unreachable leftovers of
> old debug messages, so they are free to change. Filling them with `udf #0`
> (an instruction that traps if it is ever executed), eleven after the first
> change and one after the second, brings the compressed size back to exactly the
> stock size. A test checks this.

The result: the patched `spapp` image differs from stock only inside one 128 KiB
flash erase block (block 155 of 163). That is the only block the install
rewrites.

## Functionality

✅ With two phones online, tapping the Android Auto icon on the display's home
screen opens the chooser. Pick a phone and it takes over.

✅ Tapping the phone that is already active takes you back to its Android Auto
screen *(stock ended the session)*.

What the patch does **not** change:

- **The second phone still has to connect by itself.** At start-up only the most
  recently used phone reconnects. The other **must connect** from the phone side
  *(tap the car in the phone's Bluetooth list, or a phone-side auto-connect
  setting)*. The display cannot pull a phone in *(AFAIK)*.
- **The chooser can no longer end a session.** To disconnect a phone, do it from
  the phone.
- **The chooser only opens from the home-screen icon.** It does not pop up by
  itself when the second phone arrives.
- **A vendor firmware update removes the patch.** A different firmware version
  needs the patch re-made against its own library.

## Risks: read this before you touch anything

> [!CAUTION]
> ⚠️ **<ins>If the flashing step goes wrong, the display may not start any
> more.</ins>** There is no "undo" button on a display that does not boot.
> There may be a way back, but it's untested.

What can go wrong, most serious first:

1. **You are working inside a car.** Do all of this parked, engine running or a
   charger attached so the voltage is stable, and never while driving because of
   for obvious reasons.
2. **Your display runs different firmware than the tested one.** The flashing code checks
   that the *image file* is the right one. It does **not** check what is
   currently on *your display*. Writing this image onto a display with another
   firmware version replaces its whole application partition with one that may
   not match the rest of the system. The likely result is a display stuck in a
   reboot loop. [Step 3.2](#32-check-that-your-display-holds-the-stock-image) exists to rule this out. **Do not skip it.**
3. **Power is cut during the write.** The flash block is erased and rewritten in
   place. If power drops in that window (well under a second for one block, but
   not zero), part of the application partition is blank.
4. **Flash wear or a bad block.** The tested unit had zero bad blocks. Yours may not.
5. **The remote shell is a root shell on the car's Wi-Fi hotspot.** It is
   protected by a token, and it only exists while the stick with the
   `remote_shell` file is plugged in. Take the stick out when you are done.

Things that are *not* touched:

- the bootloader
- the kernel
- the root filesystem
- the settings partitions

Only `spapp` (the application partition) is written.

Also worth knowing: the display runs `/gemn_auto.sh` from **any** USB stick as
root, with no questions asked. That is the vendor's design, and it is what makes
all of this possible. It also means you should not plug unknown sticks into it.

## Step-by-step guide

The guide has three parts.

Each part is useful on its own, and each is riskier than the one before.

| Part | What it does | Writes to flash? | Undo |
| --- | --- | --- | --- |
| 1 | Build the patched library on your PC | no | delete the files |
| 2 | Load the patch from a USB stick for one drive | no | switch the car off and on |
| 3 | Install it permanently | **yes** | flash the stock image back |

### Part 1 — Build the patch on your PC

#### 1.1 Tools

Linux or macOS with:

- Python 3, `7z`, `strings`, GNU `dd`
- `podman` or `docker` (for the test gate)
- `nc` (for the remote shell, [part 3](#part-3--install-it-permanently-flashing))
- squashfs-tools 4.6 or newer with LZO support (only for [part 3](#part-3--install-it-permanently-flashing))

On macOS, install them with Homebrew. The 7-Zip command is `7zz` there and GNU
dd is `gdd`; where a command differs, the steps below show both.

```
# macOS: 7-Zip, GNU coreutils (for gdd) and squashfs-tools
$ > brew install sevenzip coreutils squashfs
```

#### 1.2 Get the firmware

You need the vendor's release zip for **exactly** this
version: `QD507-Benz-incell-S7-QA-2026.02.05-v2.0.65.zip`. It is the vendor's
property and is not in this repository. Ask your seller for it.

```
# Unpack the release and take the full image out of it
$ > unzip QD507-Benz-incell-S7-QA-2026.02.05-v2.0.65.zip
$ > cp QD507-Benz-incell-S7-QA-2026.02.05-v2.0.65/ISPBOOOT.BIN .
```

#### 1.3 Unpack it

From the repository root:

```
# Make a folder for everything unpacked
$ > mkdir -p extracted

# Take out the flashing script embedded in the image; it says where each
# partition is. 

# Linux,
$ > dd if=ISPBOOOT.BIN of=extracted/isp_script_emmc.img bs=4096 \
      iflag=skip_bytes,count_bytes skip=$((0x5852000)) count=$((0x8800))

# macOS,
$ > gdd if=ISPBOOOT.BIN of=extracted/isp_script_emmc.img bs=4096 \
      iflag=skip_bytes,count_bytes skip=$((0x5852000)) count=$((0x8800))

# Turn the script into text
$ > strings -n 2 extracted/isp_script_emmc.img > extracted/isp_script_emmc.txt

# Cut every partition out of the image
$ > python3 -I tools/carve_isp.py ISPBOOOT.BIN extracted/isp_script_emmc.txt extracted/parts

# Unpack the application partition. 

# Linux, 
$ > 7z x -snld -oextracted/fs/spapp extracted/parts/spapp.img

# macOS,
$ > 7zz x -snld -oextracted/fs/spapp extracted/parts/spapp.img
```

Check that you have the same firmware as the tested display:

```
# Checksum of the application partition (macOS has md5sum too)
$ > md5sum extracted/parts/spapp.img
  > c86f4ed48fe6a56cc623543a51eab7c2  extracted/parts/spapp.img
```

> [!CAUTION]
> If the md5 differs, **stop**. 
>
> Your firmware is a different build and this patch is not made for it.

#### 1.4 Make the patched library

```
# Write the patched library, showing the bytes before and after at each site
$ > python3 -I usb/patches/make_chooser_patch.py
  > wrote usb/patches/libandroidautomodule.so
  >   0x27a22: ...
  >          -> ...
  >   0x25dee: ...
  >          -> ...

# Checksum of the patched library
$ > md5sum usb/patches/libandroidautomodule.so
  > 784159915baf0b71ad91bdb9be12044a  usb/patches/libandroidautomodule.so
```

The script refuses to write anything if the bytes it is about to replace are
not exactly the stock ones.

#### 1.5 Run the tests

The patch has its own tests (the instruction encodings,
the refusals, and that the patched block compresses to the stock size). The USB
script is tested inside BusyBox 1.29.3, the exact shell environment of the
display:

```
# The patch's own tests
$ > python3 -I usb/patches/test_make_chooser_patch.py
  > ...
  > OK

# Every test inside BusyBox 1.29.3; exit status 0 means all pass
$ > sh usb/test_busybox.sh
```

### Part 2 — Try it without flashing (reversible)

This loads the patch into memory for one drive. Nothing is written to the
display. Switching the car off and on brings back the stock behaviour. 

#### 2.1 Prepare a USB stick

It must have a partition table and a FAT or exFAT
partition (a normal shop-bought stick is fine). Put these in its top folder:

| File on the stick | Where it comes from |
| --- | --- |
| `gemn_auto.sh` | `usb/phase1-diag/gemn_auto.sh` |
| `libandroidautomodule.so` | `usb/patches/libandroidautomodule.so` (from [step 1.4](#14-make-the-patched-library)) |
| `patch_chooser` | an empty file with exactly this name |

```
# Where the stick is mounted on your PC
$ > STICK=/path/to/your/stick

# Copy the script and the patched library, and create the empty flag file
$ > cp usb/phase1-diag/gemn_auto.sh usb/patches/libandroidautomodule.so "$STICK"/
$ > : > "$STICK"/patch_chooser
```

#### 2.2 Plug the stick in, then start the car

Between 10 and 15 seconds after
the display boots, the Launcher is restarted once so that it loads the patch.
Expect the screen to redraw.

#### 2.3 Test it

1. Wait for the first phone to come up on Android Auto.
2. On the second phone, open Bluetooth settings and tap the car.
3. On the display, go to the home screen and tap the Android Auto icon.
4. The chooser lists both phones. Tap the one that is **not** currently showing.
5. Leave Android Auto for the display's home screen, tap the icon, and this time
   tap the phone that **is** active. You should be back in its Android Auto.
6. Also test with a single phone: leave Android Auto for the display's home
   screen, tap the icon, and check that Android Auto opens again.

#### 2.4 Check the log (optional)

After the drive, the stick holds a folder
`aa_diag_run<N>_<date>/`. In `chooser_patch.txt` you should see
`resourcemanager restarted` and `Launcher <pid> up with patch`.

> [!NOTE]
> **Why `resourcemanager` is restarted.** The daemon `resourcemanager` hands the
> screen, the audio and an "Activation" resource to the Launcher. When a Launcher
> stops while it holds one, the daemon marks that resource as broken and keeps
> the mark until the daemon itself restarts. Without the restart, the new
> Launcher could not take the resources over, and picking a phone in the chooser
> failed with `take activation source fail!`.

Good to know:

- The `patch_chooser` file is renamed to `patch_chooser.done` when it is used,
  so the patch loads once. Create the empty file again for another drive.
- With the stick in, the script also records diagnostics for 13 minutes. Those
  logs contain phone names, Bluetooth addresses and the hotspot password, and
  can contain names from your phone's contacts. Do not publish them. Keep the
  stick in until the car is off, so the stick's file system is not damaged.
- If the Launcher fails to start, the display's own watchdog reboots it, and it
  comes back stock.

If you are happy with a stick in the car, you can stop here. [Part 3](#part-3--install-it-permanently-flashing) is for
making it permanent.

### Part 3 — Install it permanently (flashing)

> [!CAUTION]
> **<ins>This is the step that can break the display.</ins>** Do [part 2](#part-2--try-it-without-flashing-reversible) first.
> If the chooser did not work from the stick, it will not work from flash
> either, and you will have taken the risk for nothing.

#### 3.1 Set up the remote shell

You need a shell on the display to check what
is on its flash before you write to it.

```
# Make a random token for the shell (never commit it)
$ > mkdir -p usb/secrets
$ > openssl rand -hex 16 > usb/secrets/remote_token

# Put the token and the empty flag file on the stick
$ > cp usb/secrets/remote_token "$STICK"/remote_token
$ > : > "$STICK"/remote_shell
```

The stick must still hold `gemn_auto.sh` from [part 2](#part-2--try-it-without-flashing-reversible). 

Start the car with the stick in, then join your laptop's Wi-Fi to the display's own hotspot (the
network your phone uses for wireless Android Auto, named `CAR-WiFi-xxxx`). Claude
read its password from the logcat files of an earlier stick run: the display
sends it to the phone during the Android Auto handshake.

```
# Who you are on the display, and its flash partitions
$ > sh usb/phase1-diag/remote.sh 'id; cat /proc/mtd'
  > uid=0(root) ...
  > dev:    size   erasesize  name
  > ...
  > mtd11: 01b00000 00020000 ...
  > ...
```

You should get `uid=0(root)` and the list of flash partitions. `mtd11` must be
the 27 MiB application partition with 128 KiB erase blocks (`erasesize`
`00020000`). If it is not, **stop**: your display's layout differs from the tested one.

> [!NOTE]
> The remote-shell commands in this part are written from Claude's notes of the
> session, not copied from a transcript. The option B commands in [step 3.5](#35-flash) have
> been run in BusyBox 1.29.3 against a copy of the image, not on the car. Read
> each one before you run it.

#### 3.2 Check that your display holds the stock image

> [!CAUTION]
> Do not skip this.

```
# Checksum of what is on the display's application partition
$ > sh usb/phase1-diag/remote.sh 'head -c 21340160 /dev/mtdblock11 | md5sum'
  > c86f4ed48fe6a56cc623543a51eab7c2  -
```

`21340160` is the size of `extracted/parts/spapp.img` in bytes. The md5 must be
the stock one from [step 1.3](#13-unpack-it). If it is anything else, **stop here**. Your display
runs different firmware, and flashing this image would overwrite its application
partition with the wrong one.

(`remote.sh` gives up on a command that prints nothing for 30 seconds. If that
happens, send the output to a file on the stick with `> /tmp/sp/mnt/sda1/md5.txt`
and read it with a second command.)

#### 3.3 Build the partition images

```
# Build the patched and the stock partition image
$ > sh usb/patches/make_spapp_image.sh
  > ok: usb/patches/spapp_patched.img (e271c446...), usb/patches/spapp_stock.img (c86f4ed4...)
```

The script protects you in two ways. It first rebuilds the *unmodified* image
and requires the result to be byte-for-byte identical to stock, which proves the
build settings are right. Then it requires the patched image to have the exact
md5 [listed above](#checksums-and-the-flash-footprint).

#### 3.4 Put both images on the stick

Copy the stock image too. It is your way
back.

```
# Copy both partition images to the stick
$ > cp usb/patches/spapp_patched.img usb/patches/spapp_stock.img "$STICK"/
```

#### 3.5 Flash

There are two ways to flash. Both run the same code (`sync_blocks` in
`gemn_auto.sh`): compare the image with the flash block by block, rewrite only
the blocks that differ, and read each one back from the flash to verify it.
They differ in who starts it and what you need for it:

| | Option A: the stick flag | Option B: by hand over the remote shell |
| --- | --- | --- |
| What you need | the stick | the stick, and a laptop on the display's hotspot ([step 3.1](#31-set-up-the-remote-shell)) |
| On the stick | `gemn_auto.sh`, both images, an empty `flash_spapp` | `gemn_auto.sh`, both images, `remote_shell`, `remote_token` |
| Who runs it | the display, by itself, at boot | you, one command at a time from the laptop |
| What you see | the log on the stick, afterwards | every step as it happens; you can stop after the dry run |
| Tested on a car | no | yes, for both versions of the patch |

##### Option A: the stick flag

Create an empty file `flash_spapp` on the stick and start the car with the
stick in.

```
# Create the empty flag file that starts the flash at boot
$ > : > "$STICK"/flash_spapp
```

About 10 seconds after boot the script checks the image's md5, writes, verifies
and reboots the display by itself. Afterwards `aa_diag_run<N>_*/spapp.txt` on
the stick should contain these lines (each followed by a time stamp):

```
# Read the flash log from the stick
$ > cat "$STICK"/aa_diag_run<N>_*/spapp.txt
  > ...
  > block 155 written
  > 1 blocks written, 163 checked
  > verified, rebooting
```

> [!IMPORTANT]
> Honest status: option A is unit-tested on a PC but has **not** been run on a
> car.
>
> Claude flashed the tested display with [option B](#option-b-by-hand-over-the-remote-shell).

##### Option B: by hand over the remote shell

The laptop only sends commands; the display does the work and reads the images
from the stick. The dry run and the write run in the background on the display
and write their output to a file on the stick, so a dropped Wi-Fi connection,
or `remote.sh` giving up after 30 silent seconds, cannot stop a write halfway.

Before you start:

- The car is parked and running.
- The stick from [step 3.4](#34-put-both-images-on-the-stick) is in the display, with `remote_shell` and
  `remote_token` from [step 3.1](#31-set-up-the-remote-shell), and **without** `flash_spapp` or
  `patch_chooser`. With `flash_spapp` on it, the display flashes by itself at
  boot ([option A](#option-a-the-stick-flag)).
- The laptop's Wi-Fi is on the display's hotspot, and `id` over `remote.sh`
  answers `uid=0(root)`, as in [step 3.1](#31-set-up-the-remote-shell).

First check that the display reads the images from the stick intact:

```
# The md5 of each image, as the display reads it from the stick
$ > sh usb/phase1-diag/remote.sh 'cd /tmp/sp/mnt/sda1 && md5sum spapp_patched.img spapp_stock.img'
  > e271c4462fb9cd4c63af6ac8505476e3  spapp_patched.img
  > c86f4ed48fe6a56cc623543a51eab7c2  spapp_stock.img
```

Then do a dry run. It compares every block of the patched image with the flash
and writes nothing. The last block of the image is shorter than the others
(106496 bytes), so only that much of it is compared.

```
# Compare the patched image with the flash, block by block; writes nothing
$ > sh usb/phase1-diag/remote.sh '
      cd /tmp/sp/mnt/sda1
      GEMN_LIB=1 . ./gemn_auto.sh
      (
        img=spapp_patched.img
        size=$(wc -c < $img)
        blocks=$(((size + 131071) / 131072))
        TMPDIR_SB=$(mktemp -d)
        i=0
        while [ $i -lt $blocks ]; do
          len=131072
          [ $(((i + 1) * 131072)) -gt $size ] && len=$((size - i * 131072))
          block_matches $img /dev/mtdblock11 131072 $i $len || echo "block $i differs"
          i=$((i + 1))
        done
        echo "dry run done, $blocks blocks checked"
      ) > dryrun.txt 2>&1 &'

# Read the result; repeat until the last line says "dry run done"
$ > sh usb/phase1-diag/remote.sh 'cat /tmp/sp/mnt/sda1/dryrun.txt'
  > block 155 differs
  > dry run done, 163 blocks checked
```
> [!CAUTION]
> If any block other than 155 differs, **stop**: the flash does not hold what
> [step 3.2](#32-check-that-your-display-holds-the-stock-image) found, or the image is not the one described here.

Now write. Only block 155 is rewritten, and it is read back from the flash
before the line `block 155 written` appears.

```
# Write the blocks that differ, in the background on the display
$ > sh usb/phase1-diag/remote.sh '
      cd /tmp/sp/mnt/sda1
      GEMN_LIB=1 . ./gemn_auto.sh
      ( sync_blocks spapp_patched.img /dev/mtdblock11 131072 ) > flash.txt 2>&1 &'

# Read the log; repeat until the summary line is there
$ > sh usb/phase1-diag/remote.sh 'cat /tmp/sp/mnt/sda1/flash.txt'
  > block 155 written
  > 1 blocks written, 163 checked
```

If it says `block 155 verify failed` instead, see
[If something goes wrong](#if-something-goes-wrong) and keep the display
powered.

Check the result independently, without the script: block 155 read straight
from the flash chip must equal block 155 of the image, and the whole partition
must have the patched md5.

```
# Block 155 from the flash chip, block 155 of the image, the whole partition
$ > sh usb/phase1-diag/remote.sh '
      nanddump -s $((155 * 131072)) -l 131072 -f - /dev/mtd11 | md5sum
      dd if=/tmp/sp/mnt/sda1/spapp_patched.img bs=131072 skip=155 count=1 2>/dev/null | md5sum
      head -c 21340160 /dev/mtdblock11 | md5sum'
  > 27a163c0...  -
  > 27a163c0...  -
  > e271c4462fb9cd4c63af6ac8505476e3  -
```
> [!WARNING]
> Do not add `-o` to `nanddump`: in BusyBox it adds the out-of-band data to the
> dump, and the md5 no longer matches.

Finally restart the display so that it runs from the new flash:

```
# Restart the display
$ > sh usb/phase1-diag/remote.sh 'reboot'
```
> [!NOTE]
> Whichever way you choose: **do not switch the car off while it is writing.**
>
> With [option B](#option-b-by-hand-over-the-remote-shell), that is until `flash.txt` has its summary line.

#### 3.6 Verify

Make sure there is no `patch_chooser` file on the stick (a
stick-loaded copy would hide what is on the flash). Leave the stick in, restart
the car and ask the display:

```
# The library's checksum, where the Launcher loads it from, and the
# partition's checksum
$ > sh usb/phase1-diag/remote.sh '
      md5sum /tmp/sp/application/lib/module/libandroidautomodule.so
      grep libandroidautomodule /proc/$(pidof Launcher)/maps | grep r-xp
      head -c 21340160 /dev/mtdblock11 | md5sum'
  > 784159915baf0b71ad91bdb9be12044a  /tmp/sp/application/lib/module/libandroidautomodule.so
  > ... r-xp ... 102:0b ... libandroidautomodule.so
  > e271c4462fb9cd4c63af6ac8505476e3  -
```

- The library's md5 is the patched one (`78415991...`).
- The Launcher maps the library from device `102:0b` (the flash partition), not
  from `00:xx` (a stick-loaded copy).
- The partition's md5 is the patched one (`e271c446...`).

Now take the stick out for good. Without it there is no remote shell and no
script running at boot. Then the real tests, the same three as in [step 2.3](#23-test-it):
switch to the other phone, go back to the active phone through the chooser,
and go back with a single phone.

#### 3.7 Going back to stock

Put `gemn_auto.sh`, `spapp_stock.img` and an empty
file named `restore_spapp` on the stick and start the car. Same mechanism, same
checks, stock image. Do not put `flash_spapp` and `restore_spapp` on the stick
together.

## If something goes wrong

| Symptom | What to do |
| --- | --- |
| [Part 2](#part-2--try-it-without-flashing-reversible): no chooser, or Android Auto misbehaves | Switch the car off and on. Everything from [part 2](#part-2--try-it-without-flashing-reversible) lives in memory only. |
| `spapp.txt` says `md5 mismatch ... nothing written` | Nothing happened. The image on the stick is damaged or the wrong one. Copy it again and recreate the flag file. |
| `spapp.txt` says `VERIFY FAILED`, or `flash.txt` says `block N verify failed` | A block did not read back correctly. **Keep the display powered** and retry the write over the remote shell with `sync_blocks` (either image) before any restart. |
| Display reboots over and over after flashing | Use the `restore_spapp` stick from [step 3.7](#37-going-back-to-stock). The USB script is started by the root file system, which the patch never touches, and it holds off the display's reboot watchdog while it writes. It was built for this case. It has never been tested in it. |
| Still dead | The vendor's own update procedure with `ISPBOOOT.BIN` rewrites every partition. Claude has not tried it. After that, it is a matter for the seller, or for someone with a serial cable and patience. |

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
| `CLAUDE.md` | The full engineering notes, written as working notes for Claude: firmware layout, function addresses and offsets, every run and finding. |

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

## Disclaimer

This is a hobby project, shared as documentation of what worked on one car. It
comes with no warranty of any kind. If you follow it, you do so at your own
risk, including the risk of a display that no longer works.

It contains no vendor firmware. It is not affiliated with or endorsed by
Mercedes-Benz, Sunplus, Google or the display's manufacturer. Android Auto is a
trademark of Google LLC; CarPlay is a trademark of Apple Inc.
