{
  description = "Unified NixOS Configuration";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.11";
    nixos-hardware = {
      url = "github:NixOS/nixos-hardware/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Hard-pinned to a release tag in the URL: lanzaboote owns Secure Boot
    # key enrollment (lanzaboote-tool runs on every boot), so it never moves
    # via the routine update sweep. A new release = edit the tag below first;
    # `nix flake update lanzaboote` and the CI include_lanzaboote toggle
    # only re-lock the tag that is there — they cannot advance the version.
    lanzaboote = {
      url = "github:nix-community/lanzaboote/v1.2.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    impermanence = {
      url = "github:nix-community/impermanence";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };

    # opencode (the coding agent) was a flake input pinned to upstream tags
    # until 2026-12-10; it now comes from stock nixpkgs (2.3.0 on the 26.11
    # pin, consumed as pkgs.opencode in home/opencode.nix). The upstream
    # flake needed its own nixpkgs-unstable eval, a libstdc++ wrap, and a
    # per-tag build gate (its vendored node_modules hash repeatedly shipped
    # stale) — all retired with the switch. 2.4.4 exists only on
    # nixpkgs-unstable; 2.3.0 was verified config- and session-compatible
    # (byte-identical session export vs 2.4.4 on a copy of the live DB).

    # Spotify desktop client patched with SpotX (ad blocking) at build
    # time. Overlay-only upstream flake (no NixOS/HM module), consumed by
    # modules/features/spotify.nix. Manual pin (update-safe never touches
    # it): the
    # upstream bot re-aligns SpotX-Bash with nixpkgs' spotify every ~6 h,
    # and we follow OUR nixpkgs — if a nixpkgs bump outpaces their pin,
    # the spotify-spotx build fails loudly ("Nixpkgs Spotify X is newer
    # than SpotX-Bash Y"). Fix: `nix flake update spotx-nix`. Deliberately
    # NOT in the update-safe list.
    spotx-nix = {
      url = "github:SpotX-Official/SpotX-Nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Noctalia — the C++ Wayland shell (bar, launcher, notifications, lock
    # screen, idle, clipboard, wallpaper, polkit agent) the niri session
    # runs on yoga in place of the retired Hyprland/lucid stack (modules/
    # features/desktop-niri.nix + home/noctalia.nix). Not in nixpkgs →
    # flake input. Pinned to release tags in the URLs (stable-tags-only):
    # bump deliberately by editing BOTH tags below, then
    # `nix flake update noctalia noctalia-greeter` re-locks them, then
    # smoke-test shell AND greeter together. Deliberately NO nixpkgs follows
    # on either input:
    # the upstream docs state a follows disables the binary cache
    # (noctalia.cachix.org, modules/core/nix.nix) and both are built against
    # their own pinned nixpkgs — the price is one extra nixpkgs eval per
    # input (nixpkgs_2 + nixpkgs_3; three evals total with base).
    noctalia.url = "github:noctalia-dev/noctalia/v5.8.0";
    # Paired greetd greeter (own bundled wlroots compositor, no session
    # compositor needed): nixosModules.default imported in desktop-niri.nix.
    noctalia-greeter.url = "github:noctalia-dev/noctalia-greeter/v1.7.3";
  };

  outputs =
    inputs@{ self, nixpkgs, ... }:
    let
      # Kept locally only to satisfy formatter and check derivations
      system = "x86_64-linux";

      # Only the .nix files, for the lint checks: a docs/scripts-only edit
      # must not rebuild or re-run the linters, and their store input stays
      # tiny instead of the whole tree.
      nixFiles = nixpkgs.lib.fileset.toSource {
        root = ./.;
        fileset = nixpkgs.lib.fileset.fileFilter (file: file.hasExt "nix") ./.;
      };

      # The four mnamer Python modules as one store path (see
      # mnamer-python-lib in the overlay below).
      mnamerPythonSrc = nixpkgs.lib.fileset.toSource {
        root = ./modules/features;
        fileset = nixpkgs.lib.fileset.unions [
          ./modules/features/mnamer-ui.py
          ./modules/features/media-provider.py
          ./modules/features/media-doer.py
          ./modules/features/mnamer-tools.py
        ];
      };

      # Overlays shared between the local pkgs (for formatter/checks) and NixOS modules
      colloidFluentOverlays = [
        (final: _prev: {
          colloid-gtk-theme = final.callPackage ./pkgs/colloid-gtk-theme.nix { };
          fluent-icon-theme = final.callPackage ./pkgs/fluent-icon-theme.nix { };
          zcode = final.callPackage ./pkgs/zcode.nix { };
          mikromcp = final.callPackage ./pkgs/mikromcp.nix { };
          is-on-ac = final.callPackage ./pkgs/is-on-ac.nix { };
          # mnamer comes from stock nixpkgs (2.7.2 on the 26.11 pin); the
          # former local pkgs/mnamer.nix pin (a copy of nixpkgs master's
          # packaging, needed while 26.05 shipped the broken 2.6.0) was
          # dropped 2026-12-10.
          #
          # Python library shared by mnamer-tools + doer. No mnamer inside,
          # so `doer` stays independent. Underscore names = importable.
          # Single fileset source: interpolating the four files directly
          # would put four single-file store paths into the closure first.
          mnamer-python-lib = final.runCommand "mnamer-python-lib" { } ''
            mkdir -p $out
            cp ${mnamerPythonSrc}/mnamer-ui.py $out/mnamer_ui.py
            cp ${mnamerPythonSrc}/media-provider.py $out/media_provider.py
            cp ${mnamerPythonSrc}/media-doer.py $out/media_doer.py
            cp ${mnamerPythonSrc}/mnamer-tools.py $out/mnamer_tools.py
          '';
        })
      ];

      # Rationale: Defer architecture binding to per-host evaluation. Avoids breaking non-x86 builds.
      mkHost = import ./lib/mkHost.nix {
        inherit
          nixpkgs
          inputs
          self
          colloidFluentOverlays
          ;
      };

      # The overlay on this pkgs set is load-bearing for the VM-test
      # outputs: host-units-smoke (tests/host-units-smoke.nix) resolves
      # pkgs.is-on-ac through the pkgs that callPackage injects, and only
      # colloidFluentOverlays defines it. Hosts apply the same overlay via
      # nixpkgs.overlays in lib/mkHost.nix.
      pkgs = import nixpkgs {
        inherit system;
        config.allowUnfree = true;
        overlays = colloidFluentOverlays;
      };
    in
    {
      formatter.${system} = pkgs.nixfmt;

      # CI/Lint Checks
      checks.${system} = {
        statix = pkgs.runCommand "statix-check" {
          nativeBuildInputs = [ pkgs.statix ];
        } "statix check ${nixFiles} && touch $out";

        deadnix = pkgs.runCommand "deadnix-check" {
          nativeBuildInputs = [ pkgs.deadnix ];
        } "deadnix --fail ${nixFiles} && touch $out";

        nixfmt = pkgs.runCommand "nixfmt-check" {
          nativeBuildInputs = [ pkgs.nixfmt ];
        } "find ${nixFiles} -name '*.nix' -exec nixfmt --check {} + && touch $out";

        # In-process battery for the mnamer-tools/doer Python tools: fake
        # mnamer + canned TVMaze JSON, real renames in a /tmp lane. Hermetic.
        mnamer-tools =
          pkgs.runCommand "mnamer-tools-battery"
            {
              nativeBuildInputs = [ pkgs.python3 ];
              MNAMER_PYLIB = pkgs.mnamer-python-lib;
              tests = ./tests/mnamer-tools;
            }
            ''
              python3 -m unittest discover -s "$tests" -t "$tests" -v
              touch $out
            '';

        # Battery for the CNL2 decryptor script (home/cnl2.py): wiki/zero/
        # PKCS#7 vectors, form parsing, plus subprocess tests of the real
        # HTTP service (direct-bind AND socket-activated via LISTEN_FDS,
        # idle-exit included). Hermetic on ephemeral ports.
        cnl2-tools =
          pkgs.runCommand "cnl2-tools-battery"
            {
              nativeBuildInputs = [
                pkgs.python3
                pkgs.openssl
              ];
              CNL2_SRC = ./home/cnl2.py;
              tests = ./tests/cnl2-tools;
            }
            ''
              python3 -m unittest discover -s "$tests" -t "$tests" -v
              touch $out
            '';
      };

      # VM tests — run via `scripts/test-suite vm` (agent gate protocol in
      # AGENTS.md § Verification workflow (QC)), not part of `checks` (CI
      # stays fast). Direct form:
      # nix build .#nixosTests.x86_64-linux.<litellm-gateway|ssh-firewall
      #   |virbr0-firewall|zram-heal|yoga-s2h-logic
      #   |nix-media-upgrade-pipeline|host-units-smoke>
      nixosTests.${system} =
        (pkgs.callPackage ./tests/litellm-firewall.nix {
          litellmModule = ./modules/features/litellm.nix;
          opensshModule = ./modules/core/openssh.nix;
        })
        // (pkgs.callPackage ./tests/virbr0-firewall.nix {
          virtualizationModule = ./modules/features/virtualization.nix;
          filesystemModule = ./modules/features/filesystem.nix;
        })
        // (pkgs.callPackage ./tests/zram-heal.nix {
          zramModule = ./modules/features/zram.nix;
        })
        // (pkgs.callPackage ./tests/yoga-s2h.nix {
          s2hModule = ./hosts/yoga/yoga-s2h.nix;
          zswapModule = ./modules/features/zswap.nix;
        })
        // (pkgs.callPackage ./tests/nix-media-pipeline.nix {
          mediaRoleModule = ./modules/roles/media.nix;
          maintenanceModule = ./hosts/nix-media/maintenance.nix;
          ntfyModule = ./hosts/nix-media/ntfy.nix;
          dockerModule = ./hosts/nix-media/docker.nix;
          sopsStubModule = import ./tests/sops-stub.nix;
        })
        // (pkgs.callPackage ./tests/host-units-smoke.nix {
          coreModule = ./modules/core;
          featuresModule = ./modules/features;
          rolesModule = ./modules/roles;
          hardwareModule = ./modules/hardware;
          diskoModule = inputs.disko.nixosModules.disko;
          homeManagerModule = inputs.home-manager.nixosModules.home-manager;
          latitudeModule = ./hosts/latitude/default.nix;
          sopsStubModule = import ./tests/sops-stub.nix;
          flakeRoot = self.outPath;
          inherit inputs self;
        });

      # Secrets/ops toolshell (SOPS_RUNBOOK.md): `nix develop` puts sops, yq,
      # age, ssh-to-age and jq on PATH — no per-command `nix shell nixpkgs#…`
      # wrappers needed.
      devShells.${system}.default = pkgs.mkShell {
        packages = with pkgs; [
          sops
          age
          ssh-to-age
          yq-go
          jq
        ];
      };

      nixosConfigurations =
        let
          # Shared argset for both yoga attrs (the desktop profiles are the
          # only field that differs — see yoga-gnome below).
          yogaArgs = {
            hostname = "yoga";
            mainUser = "dk";
            withHardware = true; # Enables /modules/hardware evaluation
            profiles = [
              "laptop"
              "desktop-niri"
            ];
            extraModules = [
              inputs.nixos-hardware.nixosModules.lenovo-yoga-7-slim-gen8
              ./hosts/yoga/default.nix
            ];
            hmModules = [ ./hosts/yoga/home.nix ];
          };
        in
        {
          # Physical Laptop: Yoga (AMD) — niri + Noctalia + noctalia-greeter.
          # Desktop switch (no config edits): rebuild from .#yoga-gnome for GNOME.
          yoga = mkHost yogaArgs;

          # Same machine, GNOME desktop (GDM) — the backup DE for when niri
          # does not fit. Switch targets, nothing else differs.
          yoga-gnome = mkHost (
            yogaArgs
            // {
              profiles = [
                "laptop"
                "desktop-gnome"
              ];
            }
          );

          # Physical Laptop: Latitude (Intel)
          latitude = mkHost {
            hostname = "latitude";
            mainUser = "dk";
            withHardware = true;
            profiles = [
              "laptop"
              "desktop-gnome"
            ];
            extraModules = [
              ./hosts/latitude/default.nix
            ];
            hmModules = [ ./hosts/latitude/home.nix ];
          };

          # Physical Media Server (Intel)
          nix-media = mkHost {
            hostname = "nix-media";
            mainUser = "dk";
            withHardware = true; # Enabled to support the physical Intel GPU for transcoding
            lix = false; # CppNix — headless server has no interactive use case for Lix improvements
            profiles = [ ];
            extraModules = [
              ./hosts/nix-media/default.nix
            ];
            hmModules = [ ./hosts/nix-media/home.nix ];
          };
        };
    };
}
