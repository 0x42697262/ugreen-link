# udev rule: device access without root

ugreen-link talks to the CM691 host bridge (05e3:0627) through usbfs
(`/dev/bus/usb/BBB/DDD`). By default that node is `root:root 0664`, so a normal user can read
descriptors but cannot claim an interface. The rule in
[`packaging/udev/70-ugreen-link.rules`](../packaging/udev/70-ugreen-link.rules) fixes that:

```
SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="05e3", ATTR{idProduct}=="0627", TAG+="uaccess", MODE="0660", GROUP="ugreen-link"
```

- `TAG+="uaccess"`: systemd-logind gives the user of the active local session an ACL on the
  node. This is the main path. It needs the rule to sort before `73-seat-late.rules`; `70-` does.
- `MODE="0660", GROUP="ugreen-link"`: fallback for sessions without logind (SSH, a system
  service). Members of the `ugreen-link` group get read/write. If the group does not exist, udev
  logs a warning, ignores `GROUP`, and `uaccess` still works.
- The bridge re-enumerates with a new address after every hardware switch. The rule matches by
  vendor/product ID, so each new node gets the same permissions.

The rule only opens the usbfs node. ugreen-link itself detaches `usb-storage` from interface 0
while it runs and re-attaches it on exit. Interface 1 (the HID keyboard/mouse that carries the
other PC's input) is never touched.

## NixOS

**Use `services.udev.packages`, not `services.udev.extraRules`.** NixOS writes `extraRules` to
`99-local.rules`, which runs *after* `73-seat-late.rules`, where logind turns the `uaccess` tag
into an ACL. With `extraRules` the tag has no effect: the node ends up `root:ugreen-link 0660`
with no ACL, and `ugreen-link debug find` reports `no write access` unless you are in the group
(seen on the NixOS laptop). A rule file named `70-…` from a package sorts before 73 and works.

Option A (recommended, no flake input needed): the rule as a tiny package.

```nix
{ pkgs, ... }:
{
  services.udev.packages = [
    (pkgs.writeTextDir "lib/udev/rules.d/70-ugreen-link.rules" ''
      SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="05e3", ATTR{idProduct}=="0627", TAG+="uaccess", MODE="0660", GROUP="ugreen-link"
    '')
  ];
  users.groups.ugreen-link = { };
}
```

Option B: the flake package, which ships the same file in `lib/udev/rules.d`.

```nix
# flake.nix of your system
inputs.ugreen-link.url = "git+file:///home/chicken/Projects/ugreen-link";

# configuration.nix (with inputs passed through specialArgs)
{ inputs, pkgs, ... }:
let ugreen-link = inputs.ugreen-link.packages.${pkgs.stdenv.hostPlatform.system}.default; in
{
  services.udev.packages = [ ugreen-link ];
  environment.systemPackages = [ ugreen-link ];
  users.groups.ugreen-link = { };
}
```

Option C (group instead of uaccess; also works with `extraRules` and for SSH sessions):

```nix
users.groups.ugreen-link = { };
users.users.<name>.extraGroups = [ "ugreen-link" ];
```

Group membership takes effect after logging out and in again (check with `id`).

Then:

```sh
sudo nixos-rebuild switch
sudo udevadm trigger --subsystem-match=usb --attr-match=idVendor=05e3 --attr-match=idProduct=0627
ugreen-link debug find        # access: read/write (ok)
```

If you used `extraRules` before, remove it: two rules for the same device are harmless, but
the 99-local copy is the one that does not grant access.

NixOS checks rules at build time with `udevadm verify --resolve-names=late`; the rule passes.

## CachyOS / Arch

```sh
sudo install -Dm644 packaging/udev/70-ugreen-link.rules /etc/udev/rules.d/70-ugreen-link.rules
sudo udevadm control --reload
sudo udevadm trigger --subsystem-match=usb --attr-match=idVendor=05e3 --attr-match=idProduct=0627
# Optional fallback group:
sudo groupadd -r ugreen-link && sudo usermod -aG ugreen-link "$USER"   # log out and in again
```

## Check it

Replugging the switch, or pressing its button (it re-enumerates), also applies the rule.

```sh
ugreen-link debug find
# device: 4-2 bus 004 dev 041 -> /dev/bus/usb/004/041
# access: read/write (ok)

getfacl /dev/bus/usb/004/041    # with uaccess: a "user:<you>:rw-" entry
```

If `access` still says `no write access`, `debug find` prints a hint. Common causes:

- NixOS with `services.udev.extraRules`: the rule runs after uaccess (see above). The node is
  `root:ugreen-link 0660` without an ACL; use `services.udev.packages` or join the group;
- you are in the group but have not logged in again since joining;
- you are not in an active local session (SSH): use the `ugreen-link` group;
- the rule file is not loaded: `udevadm test $(udevadm info -q path -n /dev/bus/usb/004/041) 2>&1 | grep ugreen`.
