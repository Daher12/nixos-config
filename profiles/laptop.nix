{
  lib,
  pkgs,
  mainUser,
  ...
}:

{
  features = {
    bluetooth.enable = lib.mkDefault true;
    power-tlp.enable = lib.mkDefault true;
    zram.enable = lib.mkDefault true;
    swapfile.enable = lib.mkDefault true; # disk overflow tier; size per host
    network-optimization.enable = lib.mkDefault true;
    # Laptops want the zen kernel; the module itself stays opt-in
    # (features.kernel default-true would force it onto every host).
    kernel.enable = lib.mkDefault true;
    kernel.variant = lib.mkDefault "zen";
    oomd.enable = lib.mkDefault true;
    secureboot.enable = lib.mkDefault true;

    vpn.tailscale.enable = lib.mkDefault true;
    # routingFeatures "client" and trustInterface true are not set: both are
    # the option defaults (nix-media overrides them for the server role).

    # sops.enable not set: false is the mkEnableOption default — hosts opt
    # in explicitly (all three currently do).

    # Common to both laptops.
    # serverIp uses the features.nas option default (Tailscale IP of nix-media).
    nas.enable = lib.mkDefault true;

    # Managed Brave policies (/etc/brave/policies/managed/origin.json):
    # Origin mode + debloat.
    brave.enable = lib.mkDefault true;

    # Spotify desktop client, SpotX-patched at build time
    # (modules/features/spotify.nix, spotx-nix flake input).
    spotify.enable = lib.mkDefault true;
  };

  # Pinned uid on both laptops: on the impermanence host (yoga) every
  # /persist file is owned by numeric id, so first-boot allocation order
  # must never shift it (live value confirmed 1000, 2026-10-16). nix-media
  # pins 1001 separately (NFS anon mapping).
  users.users.${mainUser}.uid = lib.mkDefault 1000;

  # --- Fleet laptop baseline ---
  core = {
    # Byte-identical on both laptops.
    users.description = lib.mkDefault "David";

    # SSH restricted to the home management LAN — accept rule emitted by
    # modules/core/openssh.nix (nftables required, see its description).
    openssh = {
      enable = lib.mkDefault true;
      mgmtLanCidr = lib.mkDefault "192.168.88.0/24";
    };

    boot.silent = lib.mkDefault true;
    nix.gc.automatic = lib.mkDefault true;
  };

  # NMI watchdog off on laptops: battery cost, no benefit here. Moved out
  # of core/boot.nix (2026-12-10 review) where it was wrongly coupled to
  # boot.silent — which had it silently ON on non-silent nix-media.
  boot.kernelParams = [ "nowatchdog" ];

  # VA-API info/testing tool (vainfo) — shared by both laptops' iGPUs; was
  # duplicated in hosts/yoga + hosts/latitude systemPackages until 2026-10-19.
  environment.systemPackages = [
    pkgs.libva-utils
  ];

  # --- Firewall hardening ---
  # Default-deny input (NixOS firewall default policy) with explicit holes:
  # SSH only from the home management LAN (192.168.88.0/24), plus ICMP echo.
  # Loopback and established/related are allowed by the base firewall; the
  # tailscale0 interface stays trusted via
  # features.vpn.tailscale.trustInterface, which remains the
  # remote-management path on foreign networks. Port 22 must NOT re-enter
  # allowedTCPPorts — that would re-open it on every interface.
  #
  # nftables backend (yoga switched 2026-09-13 after a repo-wide check:
  # nothing pins iptables explicitly). CAUTION: enabling this silently
  # auto-flips libvirt's firewall backend to nftables too (nixpkgs
  # default), which broke VM NAT 2026-09 — libvirt is therefore explicitly
  # pinned back to the iptables backend in
  # modules/features/virtualization.nix; its iptables-nft rules
  # (LIBVIRT_* chains) coexist with the native table.
  networking.nftables.enable = lib.mkDefault true;

  services = {
    # openssh.openFirewall NOT set here: core.openssh derives it from
    # mgmtLanCidr (null → open on all interfaces, CIDR → closed + LAN-scoped
    # nftables rule — modules/core/openssh.nix). A second mkDefault here
    # would fight that derived default if a host ever opted out of the CIDR.
    #
    # system76-scheduler removed 2026-11-25 (perf round): its foreground-boost
    # feature needs a desktop integration that reports the focused window
    # (GNOME extension / COSMIC) — no shell in this fleet provides it, so the
    # boost never engaged. What remained was cost: the execsnoop BCC watcher
    # (~200 MB RSS peak), a renice pass on every process exec (user apps sat
    # deprioritized at nice 9), and sched_autogroup_enabled forced to 0 over
    # kernel.nix's value (the kernel default of 1 applies again — the interim
    # pin to 0 was dropped 2026-12-19). No D-Bus caller existed at removal (busctl: the
    # daemon owned com.system76.Scheduler alone).
    #
    # logind lid policy: suspend on battery, clamshell awake on AC/docked.
    logind.settings.Login = {
      HandleLidSwitch = lib.mkDefault "suspend";
      HandleLidSwitchExternalPower = lib.mkDefault "ignore";
      HandleLidSwitchDocked = lib.mkDefault "ignore";
    };
  };
}
