{
  pkgs,
  lib,
  config,
  mainUser,
  fleetKeys,
  ...
}:

let
  lanIf = "enp1s0";
  sshPort = 26;
  nfsPort = 2049;

  # Staging lane for the media pipeline: the ONLY directory the pipeline
  # targets — aria downloads into it (-d) and mnamer-tools scans it
  # (paths.downloads retarget); unrarall runs wherever the user cd-ed.
  # The downloads top level stays a manual parking zone — stray files and
  # old archives there are never touched (except links.txt, which aria
  # consumes as an inbox). Single source: zsh-functions.zsh carries the
  # @mediaLane@ placeholders substituted below (was a three-site literal
  # kept in sync by comment only — audit 2026-11-18).
  mediaLane = "/mnt/storage/downloads/incoming";

  zshFunctionsRaw = builtins.readFile ./zsh-functions.zsh;
  substLane = lib.replaceStrings [ "@mediaLane@" ] [ mediaLane ];
in
{
  imports = [
    ./hardware-configuration.nix

    ./docker.nix
    ./monitoring.nix
    ./caddy.nix
    ./ntfy.nix
    ./maintenance.nix
  ];

  # --- Core Configuration ---
  core = {
    # tmpfs enable comes from modules/core/boot.nix's default; only the
    # size is host-specific.
    boot.tmpfs.size = "4G";

    nix = {
      gc = {
        automatic = true;
        dates = "Sun 04:00";
        # 30d: daily autoUpgrade generations pile up fast; boot
        # configurationLimit caps entries, so longer retention is dead weight.
        flags = "--delete-older-than 30d";
      };
      # Pinned to the old default (Monday 00:00): the module default moved to
      # Sun 04:30 on 2026-12-19, but this host's Sunday already carries the
      # docker refresh 03:00, GC 04:00, autoUpgrade 05:00 and the weekly reboot.
      optimise.dates = [ "weekly" ];
    };

    # No extra trusted user on this host: dk is already root-equivalent via
    # the docker group (root-equivalent #2), and autoUpgrade builds as root.
    # NixOS itself appends "root" to trusted-users — an empty list here keeps
    # the merged value at exactly that (dk's interactive nix over SSH keeps
    # working, just untrusted; per-flake nixConfig substituters ignored —
    # accept-flake-config is false fleet-wide anyway).
    nix.trustedUsers = [ ];

    users.defaultShell = "zsh";
    sysctl.optimizeForServer = true;

    # Declarative SSH trust: yoga's key, so the primary laptop can reach the
    # real sshd (port 26, sshPort below — scripted fleet access; Tailscale
    # SSH's browser re-auth no longer blocks automation). Additive to any
    # imperative ~/.ssh/authorized_keys (see the option's description).
    users.authorizedKeys = fleetKeys.users.dk;
  };

  roles.media = {
    enable = true;
    nfsAnonUid = 1001;
    nfsAnonGid = 982;
  };

  system.stateVersion = "24.05";

  core.openssh.enable = true;

  boot = {
    kernelParams = [ "transparent_hugepage=madvise" ];
    kernel.sysctl."vm.dirty_writeback_centisecs" = 200;
  };

  # LiteLLM gateway config (model list + provider keys + master key) for
  # features.litellm below. Dedicated side file: nix-media.yaml itself is
  # still encrypted to the retired admin key (see .sops.yaml), so new
  # nix-media secrets go into separate files until the re-encryption.
  # Root:root 0400 by sops default — the DynamicUser service reads it via
  # systemd LoadCredential.
  sops.secrets."litellm_config" = {
    sopsFile = ../../secrets/hosts/nix-media-litellm.yaml;
    restartUnits = [ "litellm.service" ];
  };

  # Silo (primary media server, docker.nix): SECRET_KEY env file for the
  # omnibus container — encrypts the bundled PostgreSQL; losing it means a
  # forced empty-database restart. Same side-file rationale as above;
  # root:root 0400 by sops default (docker units run as root).
  sops.secrets."silo_secret_key" = {
    sopsFile = ../../secrets/hosts/nix-media-silo.yaml;
    restartUnits = [ "docker-silo.service" ];
  };

  # Features enabled via standardized options
  features = {
    sops.enable = true;

    vpn.tailscale = {
      enable = true;
      trustInterface = true;
      routingFeatures = "server";
    };

    # Same TCP tuning the laptops run (profiles/laptop), for the sending
    # side of media streaming. tcpCongestionControl stays cubic, NOT the
    # module default bbr: the stock nixpkgs kernel does not build BBR
    # (TCP_CONG_BBR unset in common-config.nix, upstream Kconfig default n;
    # only zen/xanmod project configs ship it) — bbr here would fail
    # boot.sysctl. Flip to "bbr" only together with a kernel that has it
    # (features.kernel variant = "zen", or a structuredExtraConfig override).
    network-optimization = {
      enable = true;
      tcpCongestionControl = "cubic";
    };

    # OpenAI-compatible gateway for Obsidian Copilot on the tailnet devices
    # (yoga + iPhone): they call http://100.123.189.29:4001/v1 with the
    # master key from the litellm_config secret. 0.0.0.0 is safe here —
    # tailscale0 is the only firewall-trusted interface (see below), LAN
    # stays closed. Runs on the always-on server so AI survives yoga
    # being asleep/off.
    litellm = {
      enable = true;
      listenAddress = "0.0.0.0";
      configFile = config.sops.secrets."litellm_config".path;
    };

    mnamer = {
      enable = true;

      # Source dir retargeted to the staging lane (2026-11-17): the media
      # pipeline (aria downloads into it, mnamer-tools overview scans it)
      # works one level below the downloads top level, so stray files and
      # old archives there never reach mnamer. Movies/shows formats keep
      # the module defaults.
      paths.downloads = mediaLane;

      extraIgnore = [ ".*\\bnfo\\b.*" ];

      extraSettings = {
        hits = 8;
      };
    };
  };

  # Media pipeline shell helpers (aria, unrarall) — aria downloads the
  # links.txt inbox into the lane detached (one ntfy per finished batch),
  # unrarall extracts/verifies/deletes archive sets in the cwd, then
  # mnamer-tools overview / kinder-overview (and standalone `doer`) sort the
  # lane into the libraries. readFile keeps the zsh extended globs (e.g.
  # *.part0##<->.rar) free of Nix ''${-escaping. The file also carries a
  # precmd mouse-mode reset guarding against TUIs dying hard over SSH and
  # leaving the pane stuck in SGR mouse reporting.
  programs.zsh.interactiveShellInit = substLane zshFunctionsRaw;

  # Tone mapping (HDR→SDR) runs INSIDE the media containers — Silo (primary,
  # bundles jellyfin-ffmpeg) and Jellyfin (pinned fallback) — which get
  # /dev/dri passed through and carry their own userspace (LSIO bundles the
  # media/NEO runtime — NEOReadDebugKeys in docker.nix is that in-container
  # NEO). Host-side OpenCL/VPL would only serve host processes, and there
  # are none — intel-compute-runtime alone is several hundred MB of closure
  # for nothing. The load-bearing host halves are the GuC/HuC firmware
  # (enableGuc) + kernel driver; enableOpenCL/enableVpl stay off. Post-change
  # QC: play one transcode on the primary.
  hardware.intel-gpu = {
    enable = true;
    enableGuc = true;
  };

  # ncurses 6.6 doesn't ship xterm-kitty, so an ssh session from kitty hits
  # "can't find terminal definition for xterm-kitty" via /etc/set-environment.
  # This pulls the kitty/tmux terminfo outputs.
  environment.enableAllTerminfo = true;

  environment.systemPackages = [
    pkgs.mergerfs
    pkgs.xfsprogs
    pkgs.nvme-cli
    pkgs.smartmontools
    pkgs.ethtool
    pkgs.mosh
    pkgs.wget
    pkgs.aria2
    pkgs.trash-cli
    pkgs.unrar
    pkgs.unzip
    pkgs.ox
    pkgs.btop
    pkgs.fastfetch-unwrapped
  ];

  networking = {
    networkmanager.enable = false;
    useNetworkd = true;
    # networkd owns DHCP via systemd.network."10-lan" below; keep the legacy
    # per-interface toggle explicitly off so networking.useDHCP's default
    # doesn't generate a competing network config for this interface.
    interfaces.${lanIf}.useDHCP = false;

    firewall = {
      # allowedTCPPorts not set: [ ] is the upstream default. Deliberate
      # exceptions below:
      # - SSH port 26 LAN-wide (services.openssh.openFirewall below) — the
      #   management path on the home network; key-only auth via core.openssh
      #   (PasswordAuthentication and KbdInteractiveAuthentication off).
      # - roles.media handles the NFS exports.
      # tailscale0 is trusted wholesale via features.vpn.tailscale — the
      # remote path from outside the LAN. Listing the ports documents
      # intent and survives trustInterface=false.
      interfaces."tailscale0".allowedTCPPorts = [
        nfsPort
        config.features.litellm.port
        # Silo's HTTPS listener (caddy.nix :8443) — documents intent and
        # survives trustInterface=false like the entries above. LAN devices
        # use the container's HTTP port 8090 directly (docker DNAT) instead.
        config.roles.media.ports.siloHttps
      ];
    };
  };

  systemd.network = {
    links."10-${lanIf}" = {
      matchConfig.Name = lanIf;
      linkConfig.WakeOnLan = "magic";
    };
    networks."10-lan" = {
      matchConfig.Name = lanIf;
      networkConfig = {
        DHCP = "ipv4";
        IPv6AcceptRA = false;
        LinkLocalAddressing = "no";
      };
    };
    wait-online = {
      timeout = 30;
      extraArgs = [ "--interface=${lanIf}:routable" ];
    };
  };

  users = {
    users.${mainUser} = {
      uid = config.roles.media.nfsAnonUid;
      extraGroups = [ "docker" ];
    };

    groups = {
      ${mainUser}.gid = config.roles.media.nfsAnonGid;

      # Hardware GID pins consumed by docker.nix (--group-add for /dev/dri
      # access). Values equal the nixpkgs defaults (config-side no-op) — the
      # point is that gid allocation drift can't silently break QSV.
      video.gid = 26;
      render.gid = 303;
    };
  };

  # HDD streaming fix — hangs in read-ahead, not scheduler.
  # Root cause: default read_ahead_kb=128 forces tiny USB transfers, starving
  # the video buffer mid-playback.  4MB gives ~800ms of 4K video per read.
  # Scheduler=none because USB bridge chip does its own queuing; deadline
  # on top just adds latency bubbles (confirmed via iostat — 136KB dirty,
  # no writeback contention, mq-deadline was fine but unnecessary).
  # Remove these once mergerfs gets read-ahead passthrough or kernel default
  # is bumped for rotational USB:
  services.udev.extraRules = ''
    ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="sd*", ATTR{queue/rotational}=="1", ATTR{bdi/read_ahead_kb}="4096"
    ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="sd*", ATTR{queue/rotational}=="1", ATTR{queue/scheduler}="none"
  '';

  services = {
    # 26.11: journald.extraConfig → settings.Journal; RateLimitInterval
    # was renamed RateLimitIntervalSec.
    journald.settings.Journal = {
      Storage = "persistent";
      SystemMaxUse = "500M";
      SystemMaxFileSize = "50M";
      MaxRetentionSec = "2592000";
      RateLimitIntervalSec = "30s";
      RateLimitBurst = "1000";
    };

    # sshd hardening + key-only auth via core.openssh
    # (PasswordAuthentication/PermitRootLogin/UseDns off,
    # KbdInteractiveAuthentication=false — never passwords, key or
    # Tailscale only). Port 26 is deliberately open on every interface:
    # openFirewall here is the LAN-management path.
    openssh = {
      ports = [ sshPort ];
      # Pinned explicitly (equals the upstream default): this is the one
      # deliberately LAN-open port — the management path.
      openFirewall = true;
    };
    # fstrim weekly is derived by features.filesystem for the ext4 root —
    # no host-side restatement needed.

    # thermald comes from hardware.intel-gpu (mkDefault)
    # Server host — no audio stack needed. Overrides mkDefault in modules/core/audio.nix.
    # (pulseaudio.enable = false is the upstream default once pipewire is off.)
    pipewire.enable = false;
  };
  # security.rtkit.enable not set: audio.nix ties the rtkit default to
  # pipewire.enable, so this host lands at false with the stack disabled.
}
