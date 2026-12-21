# Phase 2 hardware test

Question this answers: once two PCs run the daemon and the Data Link session is Connected, does
`ugreen-link switch` (SwitchUFP 0x80) move the keyboard and mouse?

The script `packaging/hwtest/phase2-hwtest.sh` does the whole run on one laptop: access check,
daemon with `--trace`, link status every second, a menu to send the switch, clean stop, and a
tarball `~/ugreen-link-hwtest-<host>-<time>.tar.gz` (trace, daemon log, status snapshots).
Use the laptops' built-in keyboards for its menu: the switch moves the external keyboard and
mouse on the UGREEN switch.

## 0. Build and copy (NixOS)

```sh
cd ~/Projects/ugreen-link-phase2 && nix build
./result/bin/ugreen-link debug find          # expect "access: read/write (ok)"
ssh cachyos mkdir -p ugreen-link-p2
scp result/bin/ugreen-link packaging/udev/70-ugreen-link.rules packaging/hwtest/phase2-hwtest.sh cachyos:ugreen-link-p2/
```

## (a) NixOS alone (CachyOS not running ugreen-link)

```sh
bash packaging/hwtest/phase2-hwtest.sh
```

Expected (no regressions against phase 1 and the macOS capture):
- KM on NixOS: `role "Master", link ForceConnected (4)`; `timeouts` grows by 1 every ~4.1 s;
  `grants 0`; `last GetState "0x00"`.
- KM on CachyOS: `role "Slave", link Disconnected (0)`; no SendCmd at all.
- After 90 s the script stops waiting. Press `s`: `"moved":false`, exit code 8 (the firmware
  ignores the switch without a session, as with the macOS app). Press `q`.
- The last line before the tarball: `interface 0 driver after stop: usb-storage`.

## (b) Both laptops

CachyOS, first time only (installs the udev rule with sudo, then runs the test):

```sh
cd ~/ugreen-link-p2 && bash ./phase2-hwtest.sh --install-udev
```

NixOS:

```sh
cd ~/Projects/ugreen-link-phase2 && bash packaging/hwtest/phase2-hwtest.sh
```

Start them within a minute of each other. Expected:
1. Within about a second of both running: `link Connected (3)` on the laptop that has the KM,
   `link Connected (1)` on the other; `grants` > 0 and `packets out`/`in` > 0 on both.
2. Press `s` on the Master (code 3) laptop. Expected if switching needs the session:
   `"moved":true` (exit 0), the external keyboard and mouse now work on the other laptop, and
   within ~2 s both show Connected again with the codes swapped.
3. Press `s` on the other laptop: the KM comes back.
4. Press `q` on both. Send both tarballs.

If step 1 never reaches Connected: the `grants` counter tells which half failed. `grants 0` on
the Master means the bridge never granted the transmit request (open question 2 in
protocol.md); `packets out` > 0 on the Master but `packets in 0` on the other side means the
packet was granted but not delivered.

## (c) What to capture

- Always: both tarballs (`trace.log` = every CDB, data phase and CSW in hex with a monotonic
  timestamp, plus the session log as `# ...` lines; `daemon.log`; `status-*.json`).
- Optional, NixOS only: usbmon. In a separate terminal before starting the script:
  `sudo ~/ugreen-re/vm/capture.sh`, Ctrl-C after `q`. Keep the whole-bus `.pcapng`: the
  `-dev` copy is filtered to the first device address and misses the bridge after a switch.

## Manual commands (instead of the script)

```sh
ugreen-link daemon --trace /tmp/p2.trace        # terminal 1 (Ctrl-C stops it cleanly)
ugreen-link status                              # terminal 2
ugreen-link watch                               # stream link/device events
ugreen-link switch --require-link --wait 10     # exit 0 = moved, 8 = sent but no move, 6 = not linked
ugreen-link stop
```
