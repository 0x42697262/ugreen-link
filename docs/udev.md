# udev rule: device access without root

ugreen-link talks to the CM691 host bridge (05e3:0627) through usbfs
(`/dev/bus/usb/BBB/DDD`). By default that node is `root:root 0664`, so a normal user can read
descriptors but cannot claim an interface.

The default rule, [`packaging/udev/70-ugreen-link.rules`](../packaging/udev/70-ugreen-link.rules),
fixes that for the user at the screen:

```
SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="05e3", ATTR{idProduct}=="0627", TAG+="uaccess"
```

- `TAG+="uaccess"`: systemd-logind gives the user of the active local session an ACL on the
  node. It needs the rule to sort before `73-seat-late.rules`; `70-` does.
- The bridge re-enumerates with a new address after every hardware switch. The rule matches by
  vendor/product ID, so each new node gets the same ACL.
- **No `GROUP=`/`MODE=` in this rule, on purpose.** If a rule names a group that does not exist,
  systemd-udevd logs `Failed to resolve group 'ugreen-link', ignoring` and drops the whole rule
  line, `uaccess` included (seen on CachyOS: `udevadm info` showed `TAGS=:seat:`, no ACL).

Optional second rule for SSH-only or headless use (no logind session, so no `uaccess`):
[`packaging/udev/71-ugreen-link-group.rules`](../packaging/udev/71-ugreen-link-group.rules),
`MODE="0660", GROUP="ugreen-link"`. Create the group **before** installing it. It is a separate
file, so a missing group can never cancel the `uaccess` rule. **It makes every group member a remote
keyboard on the other PC, and lets them read or block the input this PC gets on the shared
keyboard** (interface 1, see below); add only users you would trust with both.

**What write access means:** whoever can write this node can send keyboard and mouse input to the
**other** PC through the bridge (type-2 reports; hardware confirmed this from both roles). The
`uaccess` rule gives that to the user at this seat only. The optional group rule gives it to every
member of the `ugreen-link` group, SSH sessions included: each of them can type into whatever
session is active on the other PC.
It also works in the other direction. usbfs write access lets a process detach `usbhid` from
interface 1 and claim it, with no extra capability (the same way ugreen-link detaches
`usb-storage` from interface 0). Interface 1 carries the keyboard and mouse input that reaches
**this** PC through the bridge, so such a process can read everything typed into this PC on the
shared keyboard, sudo passwords included, or cut that input off. It can also send SwitchUFP. See
safety.md, "Write access to the bridge".

The rules only open the usbfs node. ugreen-link itself detaches `usb-storage` from interface 0
while it runs and re-attaches it on exit. Interface 1 (the HID keyboard/mouse that carries the
other PC's input) is never touched by ugreen-link. Other programs with write access to
the node are not held to that.

## NixOS

**Use `services.udev.packages`, not `services.udev.extraRules`.** NixOS writes `extraRules` to
`99-local.rules`, which runs *after* `73-seat-late.rules`, where logind turns the `uaccess` tag
into an ACL. With `extraRules` the tag has no effect. A rule file named `70-…` from a package
sorts before 73 and works.

Option A (recommended, no flake input needed):

```nix
{ pkgs, ... }:
{
  services.udev.packages = [
    (pkgs.writeTextDir "lib/udev/rules.d/70-ugreen-link.rules" ''
      SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="05e3", ATTR{idProduct}=="0627", TAG+="uaccess"
    '')
  ];
}
```

Option B: the flake package, which ships the same file in `lib/udev/rules.d` (and the optional
group rule in `share/ugreen-link/udev/`, not installed as a rule).

```nix
# flake.nix of your system
inputs.ugreen-link.url = "github:0x42697262/ugreen-link";   # or a local clone: "git+file:///path/to/ugreen-link"

# configuration.nix (with inputs passed through specialArgs)
{ inputs, pkgs, ... }:
let ugreen-link = inputs.ugreen-link.packages.${pkgs.stdenv.hostPlatform.system}.default; in
{
  services.udev.packages = [ ugreen-link ];
  environment.systemPackages = [ ugreen-link ];
}
```

Option C (optional, SSH-only or headless): group access. Every member of the group can then type on
the other PC (see above). The group is declared in the same
configuration, so it always exists; `extraRules` is fine here because no `uaccess` is involved.

```nix
users.groups.ugreen-link = { };
users.users.<name>.extraGroups = [ "ugreen-link" ];
services.udev.extraRules = ''
  SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="05e3", ATTR{idProduct}=="0627", MODE="0660", GROUP="ugreen-link"
'';
```

Group membership takes effect after logging out and in again (check with `id`).

Then:

```sh
sudo nixos-rebuild switch
sudo udevadm trigger --subsystem-match=usb --attr-match=idVendor=05e3 --attr-match=idProduct=0627
ugreen-link debug find        # access: read/write (ok)
```

NixOS checks rules at build time with `udevadm verify --resolve-names=late --no-style`
(`nixos/modules/services/hardware/udev.nix` in nixpkgs); both rules pass that exact command.

## CachyOS / Arch

```sh
sudo install -Dm644 packaging/udev/70-ugreen-link.rules /etc/udev/rules.d/70-ugreen-link.rules
sudo udevadm control --reload
sudo udevadm trigger --subsystem-match=usb --attr-match=idVendor=05e3 --attr-match=idProduct=0627
```

`bash packaging/hwtest/phase2-hwtest.sh --install-udev` runs exactly these three commands.

If an older copy of the rule with `GROUP="ugreen-link"` is installed and the group does not
exist, the install above replaces it (same file name), which fixes the "Failed to resolve group"
warning.

Optional, for SSH-only or headless use (group first, then the rule):

```sh
sudo groupadd -r ugreen-link && sudo usermod -aG ugreen-link "$USER"   # log out and in again
sudo install -Dm644 packaging/udev/71-ugreen-link-group.rules /etc/udev/rules.d/71-ugreen-link-group.rules
sudo udevadm control --reload && sudo udevadm trigger --subsystem-match=usb --attr-match=idVendor=05e3 --attr-match=idProduct=0627
```

## Check it

Replugging the switch, or pressing its button (it re-enumerates), also applies the rule.

```sh
ugreen-link debug find
# device: 4-2 bus 004 dev 041 -> /dev/bus/usb/004/041
# access: read/write (ok)

getfacl /dev/bus/usb/004/041                       # with uaccess: a "user:<you>:rw-" entry
udevadm info -n /dev/bus/usb/004/041 | grep TAGS   # should list :uaccess:
journalctl -u systemd-udevd -b | grep -i ugreen    # "Failed to resolve group" = old rule
```

If `access` still says `no write access`, `debug find` prints a hint. Common causes:

- NixOS with `services.udev.extraRules` for the uaccess rule: it runs after uaccess (see above);
  use `services.udev.packages`;
- an old rule with `GROUP="ugreen-link"` and no such group: udevd dropped the line; reinstall
  `70-ugreen-link.rules`;
- you are not in an active local session (SSH): use the optional group rule;
- the rule file is not loaded: `udevadm test $(udevadm info -q path -n /dev/bus/usb/004/041) 2>&1 | grep ugreen`.
