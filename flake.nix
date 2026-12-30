{
  description = "ugreen-link: Linux implementation of the UGREEN Data Link app (CM691 host bridge, 05e3:0627)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      # Pinned toolchain: Zig 0.15.2.
      zig = pkgs.zig_0_15;
      # The one source of the version: `.version` in build.zig.zon (build.zig reads it too).
      version = builtins.head (
        builtins.match ''.*[.]version = "([^"]+)".*'' (
          builtins.replaceStrings [ "\n" ] [ " " ] (builtins.readFile ./build.zig.zon)
        )
      );
    in
    {
      packages.${system} = {
        default = self.packages.${system}.ugreen-link;

        # Static x86_64-linux-musl binary: copy bin/ugreen-link to any x86_64 Linux machine.
        ugreen-link = pkgs.stdenvNoCC.mkDerivation {
          pname = "ugreen-link";
          inherit version;
          src = pkgs.lib.fileset.toSource {
            root = ./.;
            fileset = pkgs.lib.fileset.unions [
              ./build.zig
              ./build.zig.zon
              ./src
              ./tests
              ./packaging
              # The test that every config key is listed there (build.zig "flags_md").
              ./docs/flags.md
              # The test that every config key is in its section 4 (build.zig "cli_spec_md").
              ./docs/cli-spec.md
            ];
          };
          nativeBuildInputs = [ zig.hook ];
          # zig.hook adds -Dcpu=baseline and -Doptimize=ReleaseSafe.
          zigBuildFlags = [ "-Dtarget=x86_64-linux-musl" ];
          zigCheckFlags = [ "-Dtarget=x86_64-linux-musl" ];
          doCheck = true;
          # Keep `#!/usr/bin/env bash` in share/ugreen-link/phase2-hwtest.sh: it is copied to other
          # distributions (CachyOS) where a /nix/store interpreter does not exist.
          dontPatchShebangs = true;
          postInstall = ''
            install -Dm444 packaging/udev/70-ugreen-link.rules \
              $out/lib/udev/rules.d/70-ugreen-link.rules
            install -Dm444 packaging/udev/71-ugreen-link-group.rules \
              $out/share/ugreen-link/udev/71-ugreen-link-group.rules
            install -Dm755 packaging/hwtest/phase2-hwtest.sh $out/share/ugreen-link/phase2-hwtest.sh
            # The portal app id (docs/mouse-crossing.md D6): Registry.Register needs this file.
            install -Dm444 packaging/desktop/io.github.ugreen_link.UgreenLink.desktop \
              $out/share/applications/io.github.ugreen_link.UgreenLink.desktop
          '';
          meta = {
            description = "Linux driver/CLI for the UGREEN CM691 USB-C sharing switch host bridge";
            platforms = [ "x86_64-linux" ];
            mainProgram = "ugreen-link";
            # The SPDX headers and LICENSE: GPL-3.0-or-later.
            license = pkgs.lib.licenses.gpl3Plus;
          };
        };
      };

      devShells.${system}.default = pkgs.mkShellNoCC {
        packages = [ zig ];
      };
    };
}
