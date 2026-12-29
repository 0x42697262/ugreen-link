#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Phase 2 hardware test, one command per laptop:
#
#   ./phase2-hwtest.sh                  # run on each laptop (NixOS and CachyOS)
#   ./phase2-hwtest.sh --install-udev   # CachyOS, first time: installs the uaccess udev rule (sudo);
#                                       # it replaces an older copy that named GROUP="ugreen-link"
#
# What it does:
#   1. checks that this user can open 05e3:0627 (debug find, no device I/O)
#   2. starts `ugreen-link daemon --wait --log-level debug --trace` in the background
#   3. prints the link status every second until it is Connected (or 90 s pass)
#   4. menu: [s] send "Invoke Port-Switching" from this laptop (switch --wait 10),
#      [t] print the status, [q] stop the daemon and pack the logs
#   5. on exit: `ugreen-link stop` (DpDisconnect if linked, usb-storage re-attached) and a
#      tarball ~/ugreen-link-hwtest-<host>-<time>.tar.gz with the trace, daemon log and status
#      snapshots.
#
# Use the laptops' built-in keyboards for this menu: the switch moves the external keyboard and
# mouse that hang off the UGREEN switch.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="${UGREEN_LINK:-}"
if [[ -z "$BIN" ]]; then
  for c in "$HERE/ugreen-link" "$HERE/../../bin/ugreen-link" "$HERE/../../result/bin/ugreen-link" "$HERE/../../zig-out/bin/ugreen-link" "$(command -v ugreen-link 2>/dev/null)"; do
    [[ -n "$c" && -x "$c" ]] && { BIN="$c"; break; }
  done
fi
[[ -x "${BIN:-}" ]] || { echo "ugreen-link binary not found (put it next to this script or set UGREEN_LINK=/path)"; exit 1; }

RULE=""
for c in "$HERE/70-ugreen-link.rules" "$HERE/../udev/70-ugreen-link.rules" "$HERE/../../lib/udev/rules.d/70-ugreen-link.rules"; do [[ -f "$c" ]] && { RULE="$c"; break; }; done

if [[ "${1:-}" == "--install-udev" ]]; then
  [[ -n "$RULE" ]] || { echo "70-ugreen-link.rules not found next to the script"; exit 1; }
  echo "installing $RULE to /etc/udev/rules.d (sudo):"
  sudo install -Dm644 "$RULE" /etc/udev/rules.d/70-ugreen-link.rules &&
    sudo udevadm control --reload &&
    sudo udevadm trigger --subsystem-match=usb --attr-match=idVendor=05e3 --attr-match=idProduct=0627 &&
    sleep 1
fi

STAMP="$(date +%Y%m%d-%H%M%S)"
# A label instead of the machine name (artifacts get shared): UGREEN_HWTEST_LABEL, else a short hash.
HOST="${UGREEN_HWTEST_LABEL:-host-$( (hostname -s 2>/dev/null || hostname) | sha256sum | cut -c1-6)}"
DIR="$HOME/ugreen-link-hwtest-$HOST-$STAMP"
mkdir -p "$DIR"
# The daemon creates this subdirectory 0700 (it refuses a socket in a non-private directory).
SOCK="$DIR/run/control.sock"
UL=("$BIN" --socket "$SOCK")
log() { echo "[$(date +%T)] $*" | tee -a "$DIR/steps.log"; }

log "binary: $BIN ($("$BIN" --version))"
log "host: $HOST, kernel $(uname -r)"
"$BIN" debug find | tee "$DIR/find.txt"
if ! grep -q "read/write (ok)" "$DIR/find.txt"; then
  echo
  echo "No write access to the bridge's usbfs node."
  if [[ -n "$RULE" ]]; then
    echo "CachyOS/Arch: run  $0 --install-udev   (installs $RULE with sudo)"
  fi
  echo "NixOS: see docs/udev.md (services.udev.packages)."
  exit 5
fi

"${UL[@]}" daemon --wait --log-level debug --trace "$DIR/trace.log" > "$DIR/daemon.log" 2>&1 &
DPID=$!
log "daemon started (pid $DPID), trace $DIR/trace.log"

cleanup() {
  if kill -0 "$DPID" 2>/dev/null; then
    "${UL[@]}" --json status > "$DIR/status-final.json" 2>/dev/null
    "${UL[@]}" stop > /dev/null 2>&1 || kill -TERM "$DPID"
    for _ in $(seq 1 60); do kill -0 "$DPID" 2>/dev/null || break; sleep 0.1; done
  fi
  wait "$DPID" 2>/dev/null
  log "daemon exit status: $?"
  if [[ -d "/sys/bus/usb/devices" ]]; then
    for d in /sys/bus/usb/devices/*:1.0; do
      p="${d%:1.0}"
      [[ -f "$p/idVendor" && "$(cat "$p/idVendor")" == 05e3 && "$(cat "$p/idProduct")" == 0627 ]] || continue
      log "interface 0 driver after stop: $(basename "$(readlink -f "$d/driver" 2>/dev/null || echo none)")"
    done
  fi
  tar -C "$(dirname "$DIR")" -czf "$DIR.tar.gz" "$(basename "$DIR")" && log "logs packed: $DIR.tar.gz"
}
trap cleanup EXIT

snap() { "${UL[@]}" --json status > "$DIR/status-$(date +%H%M%S)-$1.json" 2>/dev/null; }
linkline() { "${UL[@]}" --json status 2>/dev/null | sed -n 's/.*"role":\("[A-Za-z]*"\|null\).*"link":{"status":"\([A-Za-z]*\)","code":\([0-9]*\).*"last_state":\("0x[0-9a-f]*"\|null\).*"grants":\([0-9]*\),"timeouts":\([0-9]*\),"packets_out":\([0-9]*\),"packets_in":\([0-9]*\).*/role \1, link \2 (\3), last GetState \4, grants \5, timeouts \6, packets out \7 in \8/p'; }

log "waiting for the link (start this script on the other laptop too) ..."
for i in $(seq 1 90); do
  sleep 1
  kill -0 "$DPID" 2>/dev/null || { log "daemon exited; see $DIR/daemon.log"; tail -n 20 "$DIR/daemon.log"; exit 1; }
  line="$(linkline)"
  [[ "$line" != "${prev:-}" ]] && log "$line"
  prev="$line"
  [[ "$line" == *"link Connected"* ]] && break
done
snap linked
"${UL[@]}" status | tee -a "$DIR/steps.log"

while true; do
  echo
  read -r -p "[s] switch from this laptop, [t] status, [q] quit: " k || break
  case "$k" in
    s|S)
      snap before-switch
      log "switch --wait 10 ..."
      "${UL[@]}" --json switch --wait 10 | tee -a "$DIR/steps.log"
      log "switch exit code: ${PIPESTATUS[0]} (hint only: 0 = this side re-enumerated, 8 = it did not). Write down where the keyboard and mouse are now."
      sleep 3
      snap after-switch
      log "$(linkline)"
      ;;
    t|T) "${UL[@]}" status | tee -a "$DIR/steps.log" ;;
    q|Q) break ;;
  esac
done
