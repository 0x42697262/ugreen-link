# Reverse engineering the UGREEN Data Link protocol: redo it from scratch

This guide shows how the protocol in `docs/protocol.md` was recovered, so you can repeat every step,
check every claim, and learn the method. It covers: where the binaries come from, how to unpack and
disassemble them, where to start reading, how to record the real app's USB traffic in a macOS VM, how
to decode it, and the dead ends we hit.

Nothing from UGREEN is stored in this repository: no binaries, no disassembly dumps, no captures.
Every step below regenerates them from the device you own.

Conventions:
- `$RE` is a scratch directory outside the repo (any directory; the docs call it `$RE`).
- Addresses like `@0x197aa` are x86_64 virtual addresses in `Host_bridge_Framework`; `app:0x1000…`
  are in the main app binary. They are stable for app v1.0.001 / framework 1.03 (pkg "v1.005A").
- Tools come from nixpkgs with `nix shell`, so nothing needs a global install.

## 1. The hardware, and how to identify it without extra tools

The switch is the UGREEN CM691 "USB-C Sharing Switch 2 In 4 Out": two computers share four USB
devices (here a keyboard and a mouse). Inside it are Genesys Logic hubs plus a Genesys "host bridge"
that both computers can talk to.

Walk sysfs. Every USB device has a directory under `/sys/bus/usb/devices/` with plain-text attributes:

```sh
for d in /sys/bus/usb/devices/*; do
  [ -f "$d/idVendor" ] || continue
  printf '%-10s %s:%s %-12s %s / %s\n' "${d##*/}" "$(cat $d/idVendor)" "$(cat $d/idProduct)" \
    "$(cat $d/speed 2>/dev/null)M" "$(cat $d/manufacturer 2>/dev/null)" "$(cat $d/product 2>/dev/null)"
done
```

What we found on the Linux laptop (port numbers vary per machine):

| Port | VID:PID | What it is |
|---|---|---|
| 1-10 | 05e3:0610 | Genesys USB 2 hub (USB 2 half of the switch) |
| 1-10.3.3 | 1a86:fe10 | WCH "CH30xUDisk", 16 MB read-only flash drive with the installers |
| 4-2 | 05e3:0625 | Genesys USB 3 hub (USB 3 half) |
| 4-2.1 | **05e3:0627** | **the host bridge**: manufacturer "590A01", product "USB Storage", bcdDevice 0x7802 |

Look at the bridge's interfaces (`4-2.1:1.0`, `4-2.1:1.1`):

```sh
for i in /sys/bus/usb/devices/4-2.1:1.*; do
  echo "$i class=$(cat $i/bInterfaceClass) sub=$(cat $i/bInterfaceSubClass) \
proto=$(cat $i/bInterfaceProtocol) driver=$(basename $(readlink $i/driver) 2>/dev/null)"
done
```

- Interface 0: class 08 / subclass 05 / protocol 50 = Mass Storage, Bulk-Only. Linux shows it as
  `/dev/sr0`, a 1 GB "Virtual CD-ROM" with no filesystem.
- Interface 1: HID. Its report descriptor (`/sys/bus/usb/devices/4-2.1:1.1/*/report_descriptor`)
  is a plain 5-button mouse with wheel (report 1) and a boot keyboard with LED output (report 2).
  No vendor reports, so the control channel is **not** HID. This interface is how the other PC's
  keyboard and mouse get injected into this PC when Data Link mouse crossing is active.

Gotcha: a sysfs loop like `for d in /sys/block/sr*` runs once with the literal glob string when nothing
matches. Guard with `[ -e "$d" ] || continue`, or the loop that walks parents with `p=${p%/*}` never
ends on the empty path.

Helpful extras: `/dev/input/by-id/`, `/proc/bus/input/devices`, `lsblk -o NAME,SIZE,TYPE,MODEL`.

## 2. Getting the artifacts: the switch's built-in flash drive

The WCH flash drive (1a86:fe10) appears as `/dev/sdX` with a read-only FAT filesystem. Mount it read-only:

```sh
udisksctl mount -b /dev/sda -o ro        # check the device name with lsblk first
```

It holds `autorun.inf` ("Ugreen Driver"), `UGREEN Data Link App Install(v0.0.181).exe` (Windows) and
`UGREEN Data Link App v1.005A.pkg` (macOS). Copy both to `$RE/artifacts`.

### Unpack the macOS pkg

A `.pkg` is a xar archive; the payload inside is a gzip-compressed cpio archive.

```sh
cd $RE/artifacts
nix shell nixpkgs#_7zz -c 7zz x "UGREEN Data Link App v1.005A.pkg" -opkg
cd pkg && gzip -dc HostBridge.pkg/Payload | cpio -idm
```

Result: `UGREEN Data Link App.app`, a universal (x86_64 + arm64) menu-bar app. The interesting code is in
`Contents/Frameworks/Host_bridge_Framework.framework/Versions/A/Host_bridge_Framework`, which kept its
C++ symbols. The main binary `Contents/MacOS/UGREEN Data Link App` is a thin Objective-C UI.

Dead end: 7-Zip could not open the Windows `.exe` installer. We did not need it; the macOS build has
symbols and is enough.

## 3. Triage: find the control channel in minutes

Before disassembling, grep the strings:

```sh
FW="UGREEN Data Link App.app/Contents/Frameworks/Host_bridge_Framework.framework/Versions/A/Host_bridge_Framework"
strings -a "$FW" | grep -iE 'switch|hotkey|scsi|hid|ufp|kmkey|pipe|connect' | sort -u | head -50
nix shell nixpkgs#llvm -c llvm-nm --arch=x86_64 -C --defined-only "$FW" | sort > $RE/fw.nm
```

Names such as `GlSwitchUFP`, `GlSwitchKmKey`, `IssueScsiCmd`, `CreateSCSITask`, `SCSITaskAuthoringDevice`
tell you the app talks to the bridge with **vendor SCSI commands through IOKit SCSITask**, using the
mass-storage interface (the "CD-ROM").

## 4. Disassemble

```sh
nix shell nixpkgs#llvm -c llvm-objdump --macho --arch=x86_64 -d "$FW" > $RE/fw.asm
nix shell nixpkgs#llvm -c llvm-objdump --macho --arch=x86_64 -d \
  "UGREEN Data Link App.app/Contents/MacOS/UGREEN Data Link App" > $RE/app.asm
nix shell nixpkgs#llvm -c llvm-objdump --macho --arch=arm64 -d "$FW" > $RE/fw_arm64.asm   # cross-checks
```

`--macho` annotates Objective-C selector references, cfstrings and literal C strings in comments
(`## Objc cfstring ref: @"…"`, `## literal pool for: "…"`), which makes the app binary easy to read.

Extract one function by its label (labels are mangled and end with `:`):

```sh
fn() { awk -v L="$2:" '$0==L{p=1;print;next} p&&/^_[_A-Za-z0-9$.]+:$/{exit} p' "$1"; }
fn $RE/fw.asm _GlSwitchUFP
grep -n 'checkFwContent' $RE/fw.asm | head -3     # find a mangled label
```

Static data (initial values of globals) lives in `__DATA,__data`:

```sh
nix shell nixpkgs#llvm -c llvm-objdump --macho --arch=x86_64 -s --section=__DATA,__data "$FW" | less
```

REA (`nix shell nixpkgs#nodejs -c npx -y rea-agents@6.4.0 …`) decodes the compiled nib files
(menus, windows, buttons and their action selectors):

```sh
nix shell nixpkgs#nodejs -c npx -y rea-agents@6.4.0 decode-interface-builder \
  "$RE/artifacts/UGREEN Data Link App.app" --format json > $RE/ib.json
```

The app's own nibs (`HostBridge.nib/keyedobjects.nib`) are also plain keyed-archive binary plists:
Python's `plistlib` reads them, follow the `$objects` / `UID` references. The framework's nibs use the
newer NIBArchive format; use REA for those.

REA's native decompiler needs Ghidra; the nixpkgs Ghidra download is about 1 GB and was not needed.
llvm-objdump was enough.

## 5. Where to start reading (symbols, in order)

Read these in `fw.asm`; each one leads to the next.

| Start here | Why |
|---|---|
| `GlIssueScsiCommand` @0x8c6e | Builds every vendor CDB: byte0 0xF2, checksum in byte1, HID piggyback bytes |
| `IssueScsiCmd` @0x914a | IOKit SCSITask: CDB length 16, direction, 6000 ms timeout |
| `_GlSwitchUFP` @0x197aa, `_GlSwitchKmKey` @0x19876 | Small builders; learn the CDB layout here |
| `GetState` @0x17fc4, `ReceiveCmdProc` @0x182d5 | The polling loop and the meaning of state bits |
| `createInterface` @0x9dd5, `checkFwContent` @0xa299 | The vendor INQUIRY and the role byte ('H' / 'S') |
| `GlInitHostBridge` @0x19cc6, `InitSlotCmd` @0x8b10, `InitDataTransfer` @0x1811c | Startup order |
| `_GlTransmitPacket` @0x1886d, `ReceiveData` @0x18f6c, `ReceiveThread` @0xaf50 | The peer-to-peer packet layer |
| `SendDpConnect` @0x16ea2, `RecieveDpConnect` @0x17134, `AliveProc` @0x46a0 | How a "link" is made |
| `MacPipeListener::ReceiveData` @0x7ea8 | The local control FIFO; a ready-made list of user features |

In `app.asm`, start at `-[AppDelegate applicationDidFinishLaunching:]` (app:0x100003cb0), then
`initGUI`, `checkStatus` (the 100 ms UI loop), `getSetupIni` / `updateSetupIni` (the ini file) and the
menu actions (`SwitchUFP:`, `leftSide:`, `shareClipboard:`, …).

### Worked example: the checksum

In `GlIssueScsiCommand` the code zeroes byte1, sums all 16 bytes with SSE, and stores the negated sum
(`%r15` points at the CDB):

```
8d79: movb   $0x0, 0x1(%r15)        ; byte1 = 0
8d7e: movdqu (%r15), %xmm0          ; load 16 CDB bytes
8d83: pshufd $0xee, %xmm0, %xmm1    ; high 8 bytes
8d88: paddb  %xmm0, %xmm1           ; add low + high bytewise
8d8c: pxor   %xmm0, %xmm0
8d90: psadbw %xmm1, %xmm0           ; horizontal sum of 8 bytes
8d98: negb   %al
8d9a: movb   %al, 0x1(%r15)         ; byte1 = -sum
```

So for any CDB, `sum(cdb[0..15]) % 256 == 0`. Check it against the switch command:
`F2 87 07 80 00…` → 0xF2 + 0x87 + 0x07 + 0x80 = 0x200 → 0x00. It works for every CDB in the capture.

### Worked example: a jump table

`GlSetKmKey` @0x16b2c switches on the key index through a table at @0x16cb0 (`jmpq *%rax` after
`movslq (%rcx,%rax,4)`). Read each target: it loads a constant (modifier bit or HID usage) and calls
`GlSwitchKmKey`. That is how the "KM Function Keys" values were mapped without running anything.

## 6. Record the real app: macOS VM with USB passthrough

Static analysis gives the bytes the app can send; a capture shows what it actually sends and when.
We ran the real app in a [dockur/macos](https://github.com/dockur/macos) VM (QEMU in Docker) with only
the bridge passed through, and recorded the traffic on the Linux host with usbmon.

### 6.1 VM

`compose.yml` essentials (full file: `$RE/vm/compose.yml`):

```yaml
services:
  macos:
    image: dockurr/macos
    environment:
      VERSION: "14"            # Sonoma: dockur's default, runs apps built for 10.12+
      RAM_SIZE: "8G"
      CPU_CORES: "6"
      DISK_SIZE: "64G"
      ARGUMENTS: "-device usb-host,vendorid=0x05e3,productid=0x0627"   # only the bridge
    devices: [/dev/kvm, /dev/net/tun]
    device_cgroup_rules: ["c 189:* rmw"]      # allow any USB device node (major 189)
    volumes:
      - ./storage:/storage
      - /dev/bus/usb:/dev/bus/usb             # live bind mount, see gotchas
      - ./shared:/shared                      # 9p share for the pkg
    ports: ["127.0.0.1:8006:8006", "127.0.0.1:5900:5900"]
    restart: "no"                             # never auto-start and grab the device
```

Steps:

1. Install macOS with passthrough **off** (comment the `ARGUMENTS` line): open
   http://127.0.0.1:8006, Disk Utility → erase the VirtIO disk as APFS, then "Reinstall macOS".
   About 30 to 45 minutes.
2. Enable passthrough, then `docker compose up -d`. On Linux, `/dev/sr0` disappears; the keyboard and
   mouse stay on Linux because they are separate devices on the other bus.
3. In macOS: `sudo -S mount_9p shared`, install the pkg, grant Accessibility to the app
   (System Settings → Privacy & Security → Accessibility), relaunch it.

Rollback if input misbehaves: `docker compose stop`, or `docker kill ugreen-macos`, or replug the switch.

### 6.2 usbmon capture on the Linux host

```sh
sudo modprobe usbmon
cat /sys/bus/usb/devices/4-2.1/busnum /sys/bus/usb/devices/4-2.1/devnum     # e.g. 4 and 31
sudo setfacl -m u:$USER:r /dev/usbmon4          # dumpcap refuses to write as root here
nix shell nixpkgs#wireshark-cli -c dumpcap -i usbmon4 -s 0 -B 64 -w $RE/captures/run-bus4.pcapng
# Ctrl-C when done, then keep only the bridge:
nix shell nixpkgs#wireshark-cli -c tshark -r $RE/captures/run-bus4.pcapng \
  -Y 'usb.bus_id == 4 && usb.device_address == 31' -w $RE/captures/run-dev.pcapng
sudo setfacl -x u:$USER /dev/usbmon4
```

`$RE/vm/capture.sh` wraps all of this (finds bus/device in sysfs, records, filters, keeps both
addresses if the device re-enumerated during the capture).

### 6.3 Decode

The bridge speaks USB Mass Storage Bulk-Only: each command is a 31-byte CBW ("USBC", tag, data
length, flags, LUN, CDB length, 16 CDB bytes), an optional data phase, and a 13-byte CSW ("USBS",
tag, residue, status). A ~250-line standard-library Python script parses usbmon pcapng
(link types 189/220), pairs CBW / data / CSW by endpoint and prints them:

```sh
$RE/vm/decode.sh $RE/captures/run-dev.pcapng          # only F2 vendor commands
$RE/vm/decode.sh $RE/captures/run-dev.pcapng --all    # also standard SCSI (TEST UNIT READY, INQUIRY…)
```

Typical output:

```
[   39.021077s] frame   1443 bus 4 dev 31 tag 0x000001b3 -   len 0     lun 0 GlSwitchUFP
    CDB : f2 87 07 80 00 00 00 00 00 00 00 00 00 00 00 00
    CSW : status 0 (GOOD) residue 0
```

What the reference capture shows (summary; the timeline with frame numbers is in `docs/protocol.md`
section 5):
macOS polls TEST UNIT READY + REQUEST SENSE once per second; the app sends the vendor INQUIRY,
then KmKey, SwitchUFP(1), FlushCmdReq, then SendCmd(0x10) (a DpConnect transmit request) and
GetState every ~22 ms. No peer answers, so no 0x800-byte packet is ever transmitted.

## 7. Dead ends and gotchas (so you do not repeat them)

1. **Sending the switch command alone does nothing.** `sg_raw /dev/sr0 F2 87 07 80 00…` (as root;
   the kernel blocks unknown opcodes for non-root SG_IO with "Operation not permitted") returns
   SCSI GOOD and the KM stays put. Same for `F2 06 07 01`.
2. **Replaying the app's full startup sequence also does nothing**: vendor INQUIRY, SwitchUFP(1),
   FlushCmdReq, continuous GetState polling, then SwitchUFP(0x80). The capture later proved our bytes
   were identical to the real app's, and **the real app's "Invoke Port-Switching" did not switch
   either** with no app on the other PC. Current hypothesis: the firmware only honors it with a live
   Data Link session (both PCs running the software). This is why ugreen-link exists.
3. **"Ownership granted" is not a device grant.** It is a local auto-reset event that serializes the
   switch command against data reads (`CreateEvent` @0x18142). Do not look for it on the wire.
4. **GetState low bits are keyboard LEDs**, not connection state (`LedChanged` @0xb1b1).
5. **Every hardware switch re-enumerates the bridge** with a new USB address. The inactive host still
   sees the bridge (directly under the root port, the hubs disappear). Code must look the device up by
   VID:PID at open time and reopen after it vanishes.
6. **Role byte**: INQUIRY offset 0x2e is 'H' on the PC that owns the keyboard and mouse, 'S' on the other.
7. **QEMU in Docker loses the device after re-enumeration.** A static `devices: /dev/bus/usb` entry only
   whitelists nodes that existed at container start; use the live bind mount plus
   `device_cgroup_rules: c 189:* rmw`. Even then QEMU does not re-attach by itself; recreate the
   container (`docker compose up -d --force-recreate`).
8. **dumpcap refuses to write as root** in this setup: run it as your user with an ACL on
   `/dev/usbmonN`.
9. **`nix build … --print-out-paths | head -1`** can return the `-man` output, not the binaries. Loop
   over all printed paths and pick the one with `bin/…`.
10. **A short INQUIRY read is normal**: the bridge returns 55 of 72 bytes, then stalls the bulk-in
    endpoint (usbmon status -32). The host clears the halt and reads the CSW: status GOOD, residue 17.
    Your transport must handle this (clear halt, then read the CSW).
11. `UserGuide.pdf` is referenced by the Help menu item but is not in the bundle, and the Help item is
    hidden anyway.

## 8. Safety rules we kept

- Only send commands the official app sends, with the argument values it uses. No guessing at other
  `SwitchUFP` values, no firmware-update paths.
- Never touch the bridge's HID interface (interface 1); detach the kernel driver from interface 0 only.
- Prefer captures and static reading. Every hardware test moves your keyboard to another computer;
  keep the hardware button within reach.

## 9. Exercises

Each takes 10 to 30 minutes with the artifacts from steps 2 to 4.

1. Compute the checksum byte for GetState with length 8 (`F2 ?? 04 00 00 00 00 08 00…`) by hand, then
   find the code at @0x8d79 that computes it. (Answer: 0x02.)
2. In `GlSetKmKey` @0x16b2c, follow the jump table at @0x16cb0 and write down the payload for index 25.
   (Answer: Delete, HID usage 0x4C: `00 00 4C 00 …`.)
3. In the capture, find the frame where the app sends the KM hotkey. Which key is it, and why is it
   sent before `SwitchUFP(1)`? (Hint: `-[AppDelegate checkStatus]` app:0x1000042d5 and the
   ForceConnected status.)
4. Decode the vendor INQUIRY response in frame 351: find "GENE", the USB VID/PID, the role byte and the
   bcdDevice.
5. Find the 4-second rhythm in the capture (SendCmd → FlushCmdReq → SendCmd). Which wait in `SendCmd`
   @0x1861e times out, and where does `_GlTransmitPacket` @0x1886d call `FlushCmdReq` afterwards?
   (Answer: the `RcvCmdEvent` wait; the fail path at @0x18b9d..0x18bc1.)
6. In `MacPipeListener::ReceiveData` @0x7ea8, list every command string. Which one switches ports?
7. Read `getSetupIni` (app:0x10000576e): what happens if the ini file has its lines in a different order?
