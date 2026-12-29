#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Install ugreen-link on a non-NixOS distribution (CachyOS, Arch, others): the static binary, the
# udev rule and the portal app id desktop file, the same files the Nix package ships
# (flake.nix postInstall). docs/building.md "Install on CachyOS".
#
#   bash packaging/install.sh [--dry-run] [BINARY]      install (BINARY default ./zig-out/bin/ugreen-link)
#   bash packaging/install.sh [--dry-run] --uninstall   remove what the install put there
#
# Environment: PREFIX (default /usr/local). sudo is used only for paths this user cannot write.
# Running it again is safe: files that are already up to date are left alone.

set -euo pipefail

usage() {
  cat <<'EOF'
usage: install.sh [--dry-run] [BINARY]
       install.sh [--dry-run] --uninstall

Installs ugreen-link:
  BINARY (default ./zig-out/bin/ugreen-link)  -> $PREFIX/bin/ugreen-link
  udev/70-ugreen-link.rules                   -> /etc/udev/rules.d/70-ugreen-link.rules
  desktop/io.github.ugreen_link.UgreenLink.desktop
                                              -> $PREFIX/share/applications/
  udev/71-ugreen-link-group.rules (optional rule, not activated)
                                              -> $PREFIX/share/ugreen-link/udev/
then reloads udev and triggers the bridge (05e3:0627).

  --dry-run    print the commands without running them
  --uninstall  remove the files above and reload udev
  PREFIX       install prefix (default /usr/local)
EOF
}

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
prefix=${PREFIX:-/usr/local}
app_id=io.github.ugreen_link.UgreenLink

src_rule=$here/udev/70-ugreen-link.rules
src_group_rule=$here/udev/71-ugreen-link-group.rules
src_desktop=$here/desktop/$app_id.desktop

dst_bin=$prefix/bin/ugreen-link
dst_rule=/etc/udev/rules.d/70-ugreen-link.rules
dst_desktop=$prefix/share/applications/$app_id.desktop
dst_group_rule=$prefix/share/ugreen-link/udev/71-ugreen-link-group.rules

dry_run=0
uninstall=0
binary=./zig-out/bin/ugreen-link
binary_given=0

while (($# > 0)); do
  case $1 in
    --dry-run) dry_run=1 ;;
    --uninstall) uninstall=1 ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*)
      echo "install.sh: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if ((binary_given)); then
        echo "install.sh: only one BINARY argument is allowed" >&2
        exit 2
      fi
      binary=$1
      binary_given=1
      ;;
  esac
  shift
done

if ((uninstall && binary_given)); then
  echo "install.sh: --uninstall takes no BINARY argument" >&2
  exit 2
fi

# The nearest existing directory at or above $1.
existing_parent() {
  local d=$1
  while [[ ! -d $d ]]; do
    d=$(dirname "$d")
  done
  printf '%s\n' "$d"
}

# Prints "sudo" when the current user cannot create or replace files in directory $1.
sudo_for() {
  if ((EUID == 0)); then
    return 0
  fi
  if [[ -w $(existing_parent "$1") ]]; then
    return 0
  fi
  printf 'sudo\n'
}

# Prints the command, then runs it (not with --dry-run). The first argument is "" or "sudo".
run() {
  local priv=$1
  shift
  if [[ -n $priv ]]; then
    set -- "$priv" "$@"
  fi
  printf '+ %s\n' "$*"
  if ((dry_run == 0)); then
    "$@"
  fi
}

# install_file SRC DST MODE: copies SRC to DST unless DST already has the same content and mode.
install_file() {
  local src=$1 dst=$2 mode=$3
  if [[ -f $dst ]] && cmp -s "$src" "$dst" && [[ $(stat -c %a "$dst") == "${mode#0}" ]]; then
    printf 'unchanged: %s\n' "$dst"
    return 0
  fi
  run "$(sudo_for "$(dirname "$dst")")" install -Dm"$mode" "$src" "$dst"
}

# remove_file DST: removes DST if it exists.
remove_file() {
  local dst=$1
  if [[ ! -e $dst && ! -L $dst ]]; then
    printf 'not installed: %s\n' "$dst"
    return 0
  fi
  run "$(sudo_for "$(dirname "$dst")")" rm -f "$dst"
}

reload_udev() {
  if ! command -v udevadm >/dev/null 2>&1; then
    echo "install.sh: udevadm not found; reload the udev rules by hand (or reboot)" >&2
    return 0
  fi
  local priv=""
  if ((EUID != 0)); then
    priv=sudo
  fi
  run "$priv" udevadm control --reload
  run "$priv" udevadm trigger --subsystem-match=usb --attr-match=idVendor=05e3 --attr-match=idProduct=0627
}

for f in "$src_rule" "$src_group_rule" "$src_desktop"; do
  if [[ ! -f $f ]]; then
    echo "install.sh: missing $f (keep install.sh next to its udev/ and desktop/ folders)" >&2
    exit 1
  fi
done

if ((dry_run)); then
  echo "dry run: nothing is changed"
fi

if ((uninstall)); then
  echo "removing ugreen-link (PREFIX=$prefix)"
  remove_file "$dst_bin"
  remove_file "$dst_desktop"
  remove_file "$dst_group_rule"
  remove_file "$dst_rule"
  reload_udev
  if [[ -e /etc/udev/rules.d/71-ugreen-link-group.rules ]]; then
    echo "note: /etc/udev/rules.d/71-ugreen-link-group.rules was installed by hand; remove it the same way if you no longer want it"
  fi
  echo "done. Your config (~/.config/ugreen-link) and ~/.local/share/applications are not touched."
  exit 0
fi

if [[ ! -f $binary ]]; then
  echo "install.sh: binary not found: $binary" >&2
  echo "  build it first (zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl -Dcpu=baseline)," >&2
  echo "  or pass its path, for example: bash packaging/install.sh ./ugreen-link" >&2
  exit 1
fi
if ! version=$("$binary" --version 2>&1); then
  echo "install.sh: $binary does not run on this machine (--version failed): $version" >&2
  exit 1
fi

echo "installing $version from $binary (PREFIX=$prefix)"
install_file "$binary" "$dst_bin" 0755
install_file "$src_desktop" "$dst_desktop" 0644
install_file "$src_group_rule" "$dst_group_rule" 0644
install_file "$src_rule" "$dst_rule" 0644
reload_udev

cat <<EOF
done. Next:
  ugreen-link debug find     # expect "access: read/write (ok)" (replug the switch if not)
  ugreen-link daemon         # from a terminal in your desktop session, not from a TTY or SSH
The portal finds the desktop file through XDG_DATA_DIRS; if that variable does not list
$prefix/share, copy $dst_desktop to ~/.local/share/applications/.
EOF
