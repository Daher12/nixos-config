{
  nixpkgs,
  inputs,
  self,
  colloidFluentOverlays ? [ ],
}:
{
  hostname,
  mainUser,
  system ? "x86_64-linux",
  profiles ? [ ],
  withHardware ? false, # opt in to modules/hardware (GPU/firmware etc.)
  lix ? true, # true → Lix from nixpkgs (cached), false → CppNix
  extraModules ? [ ],
  hmModules ? [ ],
}:
let
  # Native relative paths (lib/ sits one level below the flake root) — no
  # self.outPath string arithmetic. flakeRoot stays a specialArg because
  # modules/features/sops.nix builds its secrets path from it.
  flakeRoot = self.outPath;
  profileModules = map (p: ../profiles/${p}.nix) profiles;

  baseModules = [
    ../modules/core
    ../modules/features
    ../modules/roles
  ]
  ++ nixpkgs.lib.optional withHardware ../modules/hardware
  # Physical-machine optimizations (fwupd, firmware) — every current host is
  # bare metal; a future VM host would pass withHardware = false.
  ++ nixpkgs.lib.optional withHardware {
    hardware.isPhysical = nixpkgs.lib.mkDefault true;
  };

  # Fleet SSH public keys (lib/keys.nix) — single source for the
  # authorizedKeys literals hosts declare.
  fleetKeys = import ./keys.nix;

  commonArgs = {
    inherit
      inputs
      flakeRoot
      fleetKeys
      mainUser
      ;
    homeDirectory = "/home/${mainUser}";
  };
in
nixpkgs.lib.nixosSystem {
  inherit system;
  specialArgs = commonArgs;

  modules = [
    inputs.sops-nix.nixosModules.sops
    inputs.home-manager.nixosModules.home-manager
    inputs.disko.nixosModules.disko
    {
      # Overlays go through nixpkgs.overlays (never nixpkgs.pkgs or a second
      # `import nixpkgs`), so each host has exactly one nixpkgs
      # instantiation. allowUnfree matches the flake-level pkgs in flake.nix.
      nixpkgs = {
        config.allowUnfree = true;
        overlays = colloidFluentOverlays;
      };
      networking.hostName = hostname;
      # Flake-only fleet: no channels. The flake registry and the NIX_PATH
      # nixpkgs pin come from nixpkgs' own wiring on every flake-built
      # system (nixos/modules/misc/nixpkgs-flake.nix); leftover /root
      # channel dirs after a switch only produce a non-fatal activation
      # warning (audit 2026-11-26).
      nix.channel.enable = false;
      # Traceability: `nixos-version --configuration-revision` answers "which
      # commit is running". dirtyRev covers uncommitted working trees.
      system.configurationRevision = self.rev or self.dirtyRev or null;

      home-manager = {
        useGlobalPkgs = true;
        useUserPackages = true;
        backupFileExtension = "backup";
        extraSpecialArgs = commonArgs;
        users.${mainUser}.imports = hmModules;
      };
    }
  ]
  ++ nixpkgs.lib.optional lix (
    { pkgs, ... }: {
      nix.package = pkgs.lixPackageSets.latest.lix;
    }
  )
  ++ baseModules
  ++ profileModules
  ++ extraModules;
}
