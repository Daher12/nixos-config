{
  config,
  lib,
  ...
}:

let
  cfg = config.core.nix;
in
{
  options.core.nix = {
    trustedUsers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      # [ ] fleet-wide since the 2026-12-10 review: trusting the main user
      # lets any process running as them make the daemon accept
      # user-supplied substituters/keys — a no-sudo store-write path that
      # undid the sudo hardening. Deploys run ssh + sudo on the target and
      # nix-media already narrowed this itself; re-add per host only if a
      # `nix copy --to`-style workflow needs it. root is appended by NixOS.
      default = [ ];
      description = "Users with root-equivalent nix access (trust settings, substituters). root is appended by NixOS itself.";
    };

    gc = {
      automatic = lib.mkEnableOption "automatic garbage collection";

      dates = lib.mkOption {
        type = lib.types.str;
        # Staggered against optimise.dates: both used to be "weekly" (Monday
        # 00:00) and walked the store concurrently. GC runs first — it frees
        # the paths optimise would otherwise dedupe.
        default = "Sun 03:00";
        description = "When to run garbage collection";
      };

      flags = lib.mkOption {
        type = lib.types.str;
        default = "--delete-older-than 30d";
        description = "Options passed to nix-collect-garbage";
      };
    };

    optimise = {
      automatic = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Automatically optimize Nix store";
      };
      dates = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        # 90 min after gc.dates, plus upstream's 30-min RandomizedDelaySec.
        # Both timers are Persistent (upstream default), so a laptop asleep
        # through the slot catches up at the next wake.
        default = [ "Sun 04:30" ];
        description = "When to run Nix store optimisation";
      };
    };
  };

  config = {
    nix = {
      settings = {
        experimental-features = [
          "nix-command"
          "flakes"
        ];

        # max-jobs/cores/sandbox/auto-optimise-store are not set: their values
        # here equaled the nixpkgs defaults (config/nix.nix, verified
        # 2026-11-26 audit). builders-use-substitutes is likewise gone — no
        # buildMachines are configured anywhere in the fleet.

        trusted-users = cfg.trustedUsers;

        sandbox-fallback = false;

        min-free = 5368709120;
        max-free = 21474836480;

        # Only the two EXTRA caches here: NixOS itself appends
        # cache.nixos.org (config/nix.nix: substituters via mkAfter, its key
        # as a plain list), so these plain lists concat-merge with it — no
        # dupes and no mkForce fighting future modules that add caches. The
        # official cache lands LAST in substituters (mkAfter); the cost is
        # two cheap 404s on nixpkgs paths before the official hit.
        substituters = [
          "https://nix-community.cachix.org"
          # Noctalia shell + greeter (flake inputs noctalia/noctalia-greeter,
          # yoga-niri): hits only because the inputs carry NO nixpkgs follows.
          "https://noctalia.cachix.org"
        ];

        trusted-public-keys = [
          "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
          "noctalia.cachix.org-1:pCOR47nnMEo5thcxNDtzWpOxNFQsBRglJzxWPp3dkU4="
        ];

        fallback = lib.mkDefault true;
        http-connections = lib.mkDefault 32;
        connect-timeout = 5;
        download-attempts = 3;

        # keep-derivations/keep-outputs removed 2026-12-10: true/false are the
        # built-in defaults. log-lines likewise not set: 25 is the default.
        # accept-flake-config = false is an intentional pin — Lix defaults to
        # `ask`, which would prompt (or fail non-interactively) on any foreign
        # flake that declares nixConfig.
        accept-flake-config = false;
        flake-registry = "";
      };

      # The flake registry + NIX_PATH nixpkgs pin are not set here: NixOS
      # wires both itself on flake-built systems
      # (nixos/modules/misc/nixpkgs-flake.nix — registry.nixpkgs.to +
      # nixpkgs=flake:nixpkgs). The old registry/nixPath definitions only
      # re-declared that (the self entry never even survived the merge).

      gc = lib.mkIf cfg.gc.automatic {
        automatic = true;
        inherit (cfg.gc) dates;
        options = cfg.gc.flags;
      };

      optimise = lib.mkIf cfg.optimise.automatic {
        automatic = true;
        inherit (cfg.optimise) dates;
      };

      daemonCPUSchedPolicy = lib.mkDefault "idle";
      daemonIOSchedClass = lib.mkDefault "idle";
    };
  };
}
