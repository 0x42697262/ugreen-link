# Phase 2 hardware test

Question this answers: once two PCs run the daemon and the Data Link session is Connected, does
`ugreen-link switch` (SwitchUFP 0x80) move the keyboard and mouse?

The script `packaging/hwtest/phase2-hwtest.sh` does the whole run on one laptop: access check,
daemon with `--trace` and `--log-level debug` (every log line in `daemon.log`), link status every second, a menu to send the switch, clean stop, and a
tarball `~/ugreen-link-hwtest-<host>-<time>.tar.gz` (trace, daemon log, status snapshots).
Use the laptops' built-in keyboards for its menu: the switch moves the external keyboard and
mouse on the UGREEN switch.

## 0. Build and copy (NixOS)

```sh
cd ugreen-link && nix build      # in your clone (git clone https://github.com/0x42697262/ugreen-link)
./result/bin/ugreen-link debug find          # expect "access: read/write (ok)"
ssh cachyos mkdir -p ugreen-link-p2
scp result/bin/ugreen-link packaging/udev/70-ugreen-link.rules packaging/hwtest/phase2-hwtest.sh cachyos:ugreen-link-p2/
```

## How to judge a switch

The verdict is the physical keyboard and mouse plus the trace, not the `moved` field:
- **Moved:** the external keyboard and mouse now work on the other laptop. In `trace.log` the
  SwitchUFP CDB `f2870780…` has `CSW status=0`, and soon after, the next command ends in
  `ERR DeviceLost` (this side's bridge re-enumerated).
- **Not moved:** the KM still works on the same laptop, and polling goes on after the CSW with no
  `ERR DeviceLost`.
- `moved` in the reply (and exit 0 / 8) is only a hint. It means "this side lost its device within
  the wait". An unplug or a USB error reads as `true`. A KM move that does not re-enumerate this
  side reads as `false`. Write down what the KM did.

## (a) NixOS alone (CachyOS not running ugreen-link)

```sh
bash packaging/hwtest/phase2-hwtest.sh
```

Expected (no regressions against phase 1 and the macOS capture):
- KM on NixOS: `role "Master", link ForceConnected (4)`; `timeouts` grows by 1 every ~4.1 s;
  `grants 0`; `last GetState "0x00"`.
- KM on CachyOS: `role "Slave", link Disconnected (0)`; no SendCmd at all.
- After 90 s the script stops waiting. Press `s`. Expected: the KM stays on NixOS (the firmware
  ignored the switch without a session with the macOS app too); the hint is `"moved":false`,
  exit code 8. If the KM does move to CachyOS, nothing there runs ugreen-link: press the
  hardware button on the UGREEN switch to bring it back, and note it. Press `q`.
- The last line before the tarball: `interface 0 driver after stop: usb-storage`.

## (b) Both laptops

CachyOS, first time only (installs the udev rule with sudo, then runs the test):

```sh
cd ~/ugreen-link-p2 && bash ./phase2-hwtest.sh --install-udev
```

NixOS:

```sh
cd ugreen-link && bash packaging/hwtest/phase2-hwtest.sh
```

Start them within a minute of each other. Expected:
1. Within about a second of both running: `link Connected (3)` on the laptop that has the KM,
   `link Connected (1)` on the other; `grants` > 0 and `packets out`/`in` > 0 on both.
2. Press `s` on the Master (code 3) laptop. Judge it by the KM (see "How to judge a switch").
   Expected if switching needs the session: the external keyboard and mouse now work on the
   other laptop, and within ~2 s both show Connected again with the codes swapped. The hint is
   `"moved":true` (exit 0).
3. Press `s` on the other laptop: the KM comes back.
4. Press `q` on both. Send both tarballs.

If step 1 never reaches Connected: the `grants` counter tells which half failed. `grants 0` on
the Master means the bridge never granted the transmit request (open question 2 in
protocol.md); `packets out` > 0 on the Master but `packets in 0` on the other side means the
packet was granted but not delivered.

## (c) What to capture

- Always: both tarballs (`trace.log` = every CDB, data phase and CSW in hex with a monotonic
  timestamp, plus every log line as `# [LEVEL] ...`; `daemon.log`; `status-*.json`).
- Optional, NixOS only: usbmon. In a separate terminal before starting the script:
  `sudo $RE/vm/capture.sh`, Ctrl-C after `q`. Keep the whole-bus `.pcapng`: the
  `-dev` copy is filtered to the first device address and misses the bridge after a switch.

## Manual commands (instead of the script)

```sh
ugreen-link daemon --log-level debug --trace /tmp/p2.trace   # terminal 1 (Ctrl-C stops it cleanly)
ugreen-link status                              # terminal 2
ugreen-link watch                               # stream link/device events
ugreen-link switch --require-link --wait 10     # hint: exit 0 = device re-enumerated, 8 = it did not; 6 = not linked
ugreen-link stop
```

## (d) HID injection: does a type-2 report reach the other PC?

This is the first step toward mouse crossing. It works from either role: hardware showed injected
reports reaching the other PC both from the KM owner (H) and from the other side (S). Watch the
CachyOS screen while you run each command on NixOS.

With the NixOS daemon running, `debug hid` goes through it, and the daemon refuses unless
`[ugreen-link] AllowSocketHid=1` is set (default off; `ugreen-link config set AllowSocketHid 1`, then
set it back to 0 after the test). Without a daemon, `debug hid` opens the device directly and needs
no opt-in.

1. **Without a link** (no ugreen-link running on CachyOS):
   ```sh
   ./result/bin/ugreen-link debug hid mouse 100 0       # expect the CachyOS cursor to move right ~100 units
   ./result/bin/ugreen-link debug hid key 0x04          # expect an "a" in a focused text field on CachyOS
   ```
   With no daemon on NixOS this opens the device directly (usb-storage is detached and then
   re-attached, as with every `debug` command). With the NixOS daemon running, the command goes
   through it (with the opt-in above). Both paths send the same bytes.
2. **With the link:** run the hardware test script (or `ugreen-link daemon --log-level debug`) on both laptops until
   both show Connected, then run the same two commands on NixOS.
3. Optional: `--buttons 1` with `mouse 0 0` is a left click; `key 0x04 --mod 0x02` is "A".

Record for each case:
- whether the cursor moved or the letter appeared (yes/no);
- the command's output (`IssueHidCmd report … ok (CSW passed)`, or the daemon reply);
- the NixOS `trace.log` lines with `cdb=f2040200000000080000…` and the `OUT 8:` report.

Open question this answers: does the firmware forward type-2 reports to the other PC in
ForceConnected (no session), or only with the link? Also: is the report ID passed through?
