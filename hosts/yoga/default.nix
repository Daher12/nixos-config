{
  config,
  pkgs,
  lib,
  mainUser,
  ...
}:
{
  imports = [
    ./disks.nix
    ./touchpad.nix
    ./yoga-s2h.nix
  ];

  # Touchpad episode tool (touchpad.nix): OFF — uncomment to activate. The
  # one switch installs yoga-touchpad-reset + evtest/libinput tools AND
  # pins the Mod+Shift+T capture+rebind bind (the HM side rides along).
  # features.touchpad-reset.enable = true;

  # --- Identity ---
  sops.secrets.root_password_hash = {
    neededForUsers = true;
  };

  # MikroTik MCP (mikromcp): disabled on yoga (the RouterOS sessions live
  # elsewhere) — flip to true to enable the opencode MCP server (keeps
  # ~/.mikromcp data persisted either way).
  # windows-mcp runs inside the windows11 VM (192.168.122.50, NAT bridge);
  # the opencode MCP entry only works while the VM and its server are up.
  home-manager.users.${mainUser}.custom = {
    mikrotikMcp.enable = false;
    windowsMcp.enable = true;
    # Local Click'n'Load listener (home/cnl2.nix) — replaced the Brave
    # "CNL Decryptor" extension (one less fingerprint surface, 2026-12-05).
    cnl2.enable = true;
  };

  users = {
    users.root.hashedPasswordFile = config.sops.secrets.root_password_hash.path;

    # ADB/fastboot over USB (not in core/users.nix since only yoga needs
    # it). Two halves, both required: the group must exist or the
    # extraGroups entry is silently dropped, and android-tools ships no
    # udev rules — the matching rule lives in the services block below
    # (one services attrset per file keeps statix happy).
    groups.adbusers = { };
    users.${mainUser} = {
      # uid pinned in profiles/laptop.nix (impermanence rationale there).
      extraGroups = [ "adbusers" ];
    };
  };

  # --- Hardware & Boot ---
  boot = {
    # 3 (not 0) for the 26.11 upgrade boot: the old and new generations both
    # need to be reachable in the menu if 26.11 misbehaves. Restore 0 in the
    # post-upgrade cleanup commit.
    loader.timeout = 3;
    # Resume device for hibernation: the LUKS device holding the swapfile
    # (/var/lib/swap/swapfile). Kernel param `resume` comes from this; the
    # btrfs-specific `resume_offset` is set in features.kernel.extraParams.
    resumeDevice = "/dev/mapper/cryptroot";
    initrd = {
      availableKernelModules = [
        "nvme"
        "xhci_pci"
        "usb_storage"
        "sd_mod"
      ];

      # Prevent amdgpu from loading in initrd so simpledrm survives for
      # Plymouth (symptom if it regresses: the LUKS prompt shows an ~8s delay
      # or falls back to text mode). lib.mkForce pins the allowlist so no
      # other module can add amdgpu here. Preserves btrfs/dm_mod (LUKS);
      # kvm-amd loads at stage 2 — nothing virtualizes inside the initrd.
      kernelModules = lib.mkForce [
        "btrfs"
        "dm_mod"
      ];

      # Block udev PCI modalias auto-load of amdgpu in initrd.
      # Without this, udev loads amdgpu before systemd-modules-load runs,
      # removing simpledrm before Plymouth can attach to it.
      systemd.contents."/etc/modprobe.d/no-amdgpu.conf".text = ''
        blacklist amdgpu
      '';
    };
    # ryzen_smu module + its kernel-7.2 build pin moved 2026-12-10 into
    # modules/hardware/ryzen-tdp.nix — ryzenadj is the driver's only consumer.
    blacklistedKernelModules = [ "ipheth" ];
  };

  hardware = {
    # cpu.amd.updateMicrocode comes from modules/hardware/default.nix
    # (isPhysical branch, mkDefault true).
    amd-gpu.enable = true;
    amd-kvm.enable = true;
    ryzen-tdp = {
      enable = true;
      ac = {
        stapm = 50;
        fast = 60;
        slow = 50;
        temp = 85;
      };
      # Battery: sustained 15W (was 18) caps total system draw at ~25W
      # under constant load (measured 28.3W @18W STAPM; ~10W is board/
      # screen/rest-of-system outside the SMU package budget). FAST stays
      # 25W on purpose — it only governs the short burst window, which is
      # the latency-relevant knob; STAPM/SLOW do the battery saving.
      battery = {
        stapm = 15;
        fast = 25;
        slow = 15;
        temp = 75;
      };
    };
  };

  # --- System Core ---
  system.stateVersion = "25.11";
  # User description + SSH mgmt-LAN scoping (core.users.description,
  # core.openssh) come from profiles/laptop.nix; boot (bgrt, 2G tmpfs) and
  # the fish shell from the core module defaults.

  networking = {
    # --- WiFi (iwd) tuning ---
    # iwd is the backend (core.networking.backend = "iwd") and has no client-side
    # switch for 802.11r FT, so the AX210 roaming handoff failures can't be
    # disabled here — only worked around. RoamRetryInterval spaces out retries
    # after a failed FT handover.
    #
    # Band-flap damping (2026-10-06): home SSID is one mesh SSID across several
    # APs/radios; both bands hover right at iwd's default roam thresholds
    # (-70/-76 dBm), so every roam-scan flips to the other band and back
    # (617 roam-info events in one boot). Lower thresholds = lazier roaming —
    # only switch when the link is genuinely weak (CriticalRoam* stays at
    # defaults -80/-82 as the must-roam floor). BandModifier5GHz biases BSS
    # ranking toward 5GHz when both bands are viable. Spellings per iwd 3.12
    # iwd.config(5): RoamThreshold5G, BandModifier5GHz.
    wireless.iwd.settings = {
      General = {
        RoamRetryInterval = 120;
        # 2.4→5GHz bias, retuned 2026-11-28 (the -74/-80/2.0 combo let a
        # mediocre 5GHz lose to a mediocre 2.4GHz too often where both are
        # visible). BandModifier5GHz 2.5 is the main lever (BSS ranking);
        # RoamThreshold -73 re-evaluates a weakening 2.4GHz link slightly
        # sooner so a visible 5GHz can win the roam scan (NOT the -70
        # default — that re-arms the Oct 2026 band flap, comment above);
        # RoamThreshold5G -82 holds a 5GHz link 2dB deeper before fleeing.
        # Revert to -74/-80/2.0 if roam-info counts at fixed positions
        # climb back toward October levels. The 2026-11-28 audit also
        # found the evening-desk spot sees NO 5GHz BSS at all (2.4GHz ch1
        # only, -63..-83dBm) — thresholds cannot conjure coverage; that
        # spot needs an AP-side fix.
        RoamThreshold = -73;
        RoamThreshold5G = -82;
      };
      Rank = {
        BandModifier5GHz = 2.5;
      };
    };

    # Firewall hardening (default-deny input, mgmt-LAN SSH, nftables
    # backend incl. the libvirt backend caution) lives in
    # profiles/laptop.nix now — shared verbatim with latitude.
  };

  # --- Features ---
  features = {
    impermanence = {
      enable = true;
      device = "/dev/mapper/cryptroot";
    };

    secureboot.enable = true;
    # nas + brave enables come from profiles/laptop.nix (fleet laptop
    # baseline).

    # IPv6 large-packet blackhole (direction undetermined) on the
    # Telekom<->Microsoft transit path: TLS to the Outlook login CDN hangs
    # mid-session, intermittently; route those prefixes onto IPv4.
    # Rationale in the module.
    microsoft-v6-avoid.enable = true;

    desktop-gnome.autoLogin = true; # only effective in the yoga-gnome attr (GDM)

    onlyoffice = {
      enable = true;
      installCompatibilityFonts = false;
      # Bigger in-app cursor, injected per app by the .desktop wrap
      # (modules/features/onlyoffice.nix). NOT exported globally: /etc/
      # profile (sessionVariables) sources after home/sessionVariables, so
      # a global XCURSOR_SIZE=64 would beat theme.nix's 32 for the whole
      # session — oversized cursor on the boot lock screen (2026-10-18,
      # uwsm era; the ordering survives its retirement).
      cursorSize = 64;
    };

    sops = {
      enable = true;
      # Decrypt with the persisted ed25519 SSH host key (converted on the fly
      # by sops-nix). No /var/lib/sops-nix/key.txt to provision — the identity
      # survives impermanence wipes and reinstalls. Recipient = ssh-to-age of
      # the host key pub (see .sops.yaml).
      method = "ssh";
    };

    # zswap (2026-12-14) replaced zram: a compressed CACHE in front of the
    # 16G swapfile instead of a second swap device. Same topology lesson as
    # the zram-only days (features.swapfile below) — one disk tier, no
    # second swap device to heal around hibernation: the zram dance's three
    # failure modes (EBUSY / ENOENT-after-reset / s2h resume race) are gone
    # because the s2h hook now flips a sysfs parameter instead of tearing
    # down a block device (REPO_OVERVIEW § Power tuning status has the
    # decision record). The explicit zram.enable = false is LOAD-BEARING:
    # profiles/laptop.nix defaults zram on for latitude, and zswap.nix
    # asserts the two never coexist (zswap fronts every swap device —
    # double compression). maxPoolPercent=20 → ~3.0G true physical cap (of
    # MemTotal 14.8G); unlike zram's rejected mem_limit (REJECTED
    # 2026-12-10: pool exhaustion = write I/O errors, no valve), zswap
    # bypasses incompressible pages to the file and evicts LRU pages to it
    # at the cap. shrinker stays off (kernel default N) so the NVMe keeps
    # sleeping on battery. Hibernation-envelope notes: REPO_OVERVIEW.
    zram.enable = false;
    zswap = {
      enable = true;
      maxPoolPercent = 20;
    };

    filesystem = {
      type = "btrfs";
      btrfs = {
        autoScrub = true;
        scrubFilesystems = [ "/persist" ];
        autoBalance = true;
      };
    };

    kernel.extraParams = [
      # zswap.enabled=0 removed 2026-12-14: features.zswap now owns the
      # zswap cmdline params (enabled=1, compressor, max_pool_percent).
      "amd_pstate=active"
      # amdgpu.ppfeaturemask (full unlock) removed 2026-10-24: nothing in
      # the fleet reads the GPU power-play tables (ryzenadj talks to the
      # CPU SMU, not the GPU) — it only widened the GPU clocking attack
      # surface. Re-add "amdgpu.ppfeaturemask=0xffffffff" if GPU-side
      # overclock/undervolt tooling is ever used.
      # Hibernation to the btrfs swapfile (/var/lib/swap/swapfile). The offset
      # is the swapfile's *device-physical* start (NOT filefrag's value):
      #   sudo btrfs inspect-internal map-swapfile -r /var/lib/swap/swapfile
      # Derived 2026-09-03. Valid as long as the swapfile's first extent stays
      # put — it is pinned by swapon from boot, and balance/scrub skip active
      # swapfile block groups. If hibernate ever boots normally instead of
      # resuming (stale offset = lost session, no corruption), re-derive it.
      "resume_offset=7697093"
    ];

    virtualization = {
      enable = true;
      guests = {
        # Domain XML is manual virt-manager state. Fresh 26H2 install
        # (2026-10-02), renamed into the old identity — MAC inherited.
        # IP moved from .139 to .50 on 2026-12-11 to sit outside the DHCP
        # pool (the module enforces 2-99 for reservations).
        # Before risky guest updates (iTunes & co):
        # virsh snapshot-create-as windows11 <label>
        windows11 = {
          desktopName = "Windows 11";
          ip = "192.168.122.50";
          mac = "52:54:00:03:b9:49";
        };
      };
    };

    power-tlp = {
      # tlp-pd D-Bus interface on (feature option, see modules/features/power-tlp.nix).
      pd.enable = true;

      settings = {
        # TLP_DEFAULT_MODE="BAT" dropped 2026-11-25: legacy key, only read when
        # the power source is unknown or auto-switching is off — dead under the
        # TLP_AUTO_SWITCH=2 default (verified against TLP 1.9.1's
        # tlp-func-base; live AC/battery profile switching proves auto is on).
        # amd_pstate=active on the kernel cmdline (and TLP's own default)
        # already select the active cpufreq driver; CPU_SCALING_MIN_FREQ was
        # dropped 2026-10-24 — it pinned the hardware floor (no-op). The
        # CPU_SCALING_GOVERNOR_ON_AC/BAT="powersave" pair went 2026-12-10:
        # identical to the feature module's mkDefault, no override value.
        CPU_ENERGY_PERF_POLICY_ON_AC = "balance_performance";
        CPU_ENERGY_PERF_POLICY_ON_BAT = "balance_power";
        PLATFORM_PROFILE_ON_AC = "performance";
        PLATFORM_PROFILE_ON_BAT = "balanced";
        PCIE_ASPM_ON_BAT = "powersupersave";
        # Boost per profile: OFF in power-saver (max-runtime mode), explicitly
        # ON in performance/balanced. The explicit 1s are load-bearing: with
        # only CPU_BOOST_ON_SAV configured, TLP leaves boost untouched in every
        # other profile — a visit to power-saver left boost=0 for the rest of
        # the session (stress-ng "boost is disabled", found live 2026-11-25).
        # Boost-on in BAL is a standing decision (REPO_OVERVIEW §power tuning,
        # deliberately-not-done: boost-off trades exactly the responsiveness
        # this balance is built around).
        #
        # Key names are TLP 1.9.1's: set_cpu_boost_all (func.d/10-tlp-func-cpu)
        # reads CPU_BOOST_ON_AC for performance, CPU_BOOST_ON_BAT for balanced
        # and CPU_BOOST_ON_SAV for power-saver. The _PRF/_BAL spelling only
        # exists from TLP 1.11 — 1.9.1 ignores unknown keys without a warning,
        # which silently re-opened the leak (caught in QC 2026-11-25).
        CPU_BOOST_ON_AC = 1;
        CPU_BOOST_ON_BAT = 1;
        CPU_BOOST_ON_SAV = 0;
      };
    };
  };

  # --- Swap ---
  # Disk-backed overflow via features.swapfile (pattern + rationale in the
  # module). /var/lib/swap is on /persist so the file survives root reset;
  # btrfs mkswapfile keeps it NOCOW-safe (NODATACOW also excludes the file
  # from compression). 16G for hibernation-image headroom.
  features.swapfile = {
    enable = true;
    sizeMiB = 16 * 1024;
  };

  # --- Services & Systemd ---
  systemd = {
    # Go straight to s2idle: this firmware advertises S3 but rejects it
    # instantly ("PM: suspend entry (deep)" → exit in the same second, every
    # cycle; mem_sleep_default=deep comes from nixos-hardware). The "then
    # hibernate after 2h" half of suspend-then-hibernate is implemented by
    # the system-sleep hook below — systemd 260's built-in s2h silently
    # cancels itself on this machine (see REPO_OVERVIEW Known Gotchas).
    sleep.settings.Sleep = {
      # systemd 260's sleep.conf key for /sys/power/mem_sleep is
      # MemorySleepMode= — "SuspendMode=" is NOT a valid key and is silently
      # ignored (journal 2026-09-07: every suspend tried "deep" first, the
      # firmware rejected it in the same second, and systemd's own <5s
      # retry fell back to s2idle). With the right key, systemd-sleep
      # writes s2idle to mem_sleep directly and the dead deep attempt
      # disappears.
      MemorySleepMode = "s2idle";
      # Write the image, then power off via plain shutdown instead of the
      # firmware's ACPI-S4 platform path. This firmware's ACPI power
      # management is untrustworthy (broken S3, RTC wakealarm truncation
      # bug); the 2026-09-06 hibernate attempt died in exactly that
      # platform handoff. Resume from disk is identical either way.
      # (Verified applied: /sys/power/disk showed [shutdown] selected after
      # the 2026-09-07 04:00 hibernate.)
      HibernateMode = "shutdown";
    };
    tmpfiles.rules = [
      # Cap the hibernation image at 4G. This drives how deep the kernel's
      # pre-snapshot reclaim goes (the screen-dark wait before the image is
      # taken): 2G gave 3.6x free-page margin but produced 17-minute
      # reclaims on heavy sessions (2026-09-07 22:19). The old 5.9G kernel
      # default was only dangerous BEFORE the hook disabled zswap first (a
      # populated compressed pool keeps swapped pages resident in RAM —
      # same class as the 2026-09-03/06 ENOMEM aborts under the old zram
      # setup); with the disable in place 4G halves the reclaim while
      # keeping >1.5x margin. Check margins in the journal:
      # "Normal pages needed: X, available pages: Y".
      "w /sys/power/image_size - - - - 4294967296"
      # FnLock ON = F1-F12 send real F-keys by default (Fn+key = media) —
      # polarity proven by evdev capture 2026-10-06 (fn_lock=1: bare F1 →
      # KEY_F1; 0: bare F1 → XF86 mute). The bit persists in the EC across
      # reboots; this pins the preferred default each boot. Toggle freely
      # with Fn+Esc during a session (the FnLk LED mirrors the bit).
      "w /sys/class/leds/platform::fnlock/brightness - - - - 1"
      "d /persist 0755 root root - -"
      "d /persist/home/ 0711 ${mainUser} ${mainUser} - -"
      "d /persist/home/${mainUser} 0700 ${mainUser} ${mainUser} - -"
    ];

    # Post-resume wifi heal for the EC rfkill wedge: after s2idle resume the
    # radio is sometimes left soft-blocked and connects fail generically
    # (journal 2026-10-24 22:49: 3-minute outage, healed only by a manual
    # rfkill toggle; the same EC state soft-blocks wifi at every boot, where
    # iwd's retry recovers it in seconds). Wait out the normal reconnect,
    # then cycle the radio once and give iwd 40s to reassociate. Always
    # exits 0 — "no known network nearby" is normal, not a unit failure.
    # HibernateMode=shutdown below only changes the power-off path; resume
    # restores the SAME boot (verified 2026-11-28 — the hibernate-spanning
    # boot kept one boot id), and hibernate.target is reached at resume
    # (oneshot semantics: active only after the sleep completes), so this
    # unit legitimately runs once per wake — suspend-queued at s2idle wakes,
    # hibernate-queued at image resumes. The suspend-then-hibernate bug was
    # that the suspend-queued instance, frozen mid-sleep through the
    # hibernate, ALSO completed at image resume and raced the fresh one —
    # every such cycle logged a premature radio cycle (12/12, journal
    # Nov 8-28 2026) — hence the hibernate-crossing re-wait in the script.
    services.yoga-wifi-resume-heal = {
      description = "Post-resume wifi radio heal (EC rfkill wedge)";
      # Resume idiom: jobs wanted by the sleep targets are queued at sleep
      # entry and run after wake. suspend-then-hibernate (yoga-s2h) can
      # trigger this twice per cycle; the connection check makes that
      # harmless.
      after = [
        "suspend.target"
        "hibernate.target"
      ];
      wantedBy = [
        "suspend.target"
        "hibernate.target"
      ];
      unitConfig.ConditionPathExists = "/sys/class/net/wlan0";
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "2min";
      };
      path = [
        pkgs.networkmanager
        pkgs.systemd
      ];
      # Match the full state token "100 (connected": a bare "connected"
      # pattern also matches "30 (disconnected)" and the heal would never
      # fire (caught in QC 2026-10-28).
      script = ''
        sleep 8
        # If a hibernate COMPLETED after this unit started, the sleep above
        # was frozen mid-wait through it and expired instantly at image
        # resume — restart the wait window before judging (see the comment
        # above; plain s2idle never trips this: systemd-hibernate.service
        # reports 0 when it never ran this boot).
        unit_start=$(systemctl show yoga-wifi-resume-heal.service -p InactiveExitTimestampMonotonic --value)
        hib_done=$(systemctl show systemd-hibernate.service -p ActiveEnterTimestampMonotonic --value)
        if [ -n "$hib_done" ] && [ "$hib_done" -gt "$unit_start" ] 2>/dev/null; then
          echo "slept through hibernate entry - restarting connection wait"
          sleep 8
        fi
        if nmcli -t -f GENERAL.STATE device show wlan0 2>/dev/null | grep -q '100 (connected'; then
          echo "wifi connected after resume wait, no heal needed"
          exit 0
        fi
        echo "wlan0 not connected 8s after resume - cycling radio (EC rfkill wedge heal)"
        nmcli radio wifi off
        sleep 2
        nmcli radio wifi on
        i=0
        while [ "$i" -lt 20 ]; do
          sleep 2
          if nmcli -t -f GENERAL.STATE device show wlan0 2>/dev/null | grep -q '100 (connected'; then
            echo "reconnected after radio cycle"
            exit 0
          fi
          i=$((i + 1))
        done
        echo "still not connected 40s after radio cycle (no known network?) - done"
        exit 0
      '';
    };

    # Boot de-stall (2026-11-28 audit): systemd-tpm2-setup takes ~4s on
    # this TPM (3x Esys_NV_DefineSpace 0x14c retries) and its upstream
    # Before=sysinit.target puts that on the critical path — sysinit.target
    # entered 1ms after the unit finished while every other dependency was
    # done 3.2s earlier. LUKS here is passphrase-only (no TPM2 keyslot), so
    # nothing at boot needs the SRK this early. The empty list item is
    # load-bearing: drop-in list semantics reset Before= to empty, then
    # re-add only shutdown.target. Verify after switch:
    #   systemctl show systemd-tpm2-setup -p Before
    # Delete this override if systemd-cryptenroll TPM auto-unlock is added.
    services.systemd-tpm2-setup.unitConfig.Before = lib.mkForce [
      ""
      "shutdown.target"
    ];
  };

  services = {
    # Lid policy is inherited from profiles/laptop.nix (suspend on battery,
    # ignore on AC/docked) — deliberately NOT "suspend-then-hibernate":
    # systemd 260's built-in s2h never hibernates on this machine. The
    # "then hibernate after 2h" half lives in the system-sleep hook below
    # instead (hosts/yoga/yoga-s2h.nix — full design rationale and the
    # s2h failure analysis in its header and REPO_OVERVIEW Known Gotchas).

    # journald 200M cap: core fleet default (modules/core/systemd.nix).
    # sshd hardening via core.openssh (PasswordAuthentication=no,
    # PermitRootLogin=no, UseDns=no).

    # Generic ADB/fastboot rule for the adbusers group (see the users
    # block above): match the Android debug interface (class ff,
    # subclass 42, proto 01, exposed by udev's usb_id as
    # ID_USB_INTERFACES) — covers adb AND fastboot for any vendor, no
    # vendor-ID list to maintain. TAG+=uaccess additionally ACLs the
    # node for the seated user.
    udev.extraRules = ''
      SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ENV{ID_USB_INTERFACES}=="*ff4201*", MODE="0664", GROUP="adbusers", TAG+="uaccess"
    '';
  };

  # --- Environment & Filesystems ---
  environment = {
    systemPackages = [
      pkgs.android-tools
      pkgs.vulkan-tools

      # Media playback/inspection. mpv-unwrapped, not pkgs.mpv: the wrapped
      # variant drags in yt-dlp (Python env, ~200 MiB fetched) for streaming
      # URLs we don't use. ffmpeg/lua/libplacebo are already in the system
      # closure (freerdp), so the marginal cost is ~50 MiB unpacked.
      pkgs.mpv-unwrapped

      # GStreamer plugins for Nautilus' "Audio/Video" properties tab (it asks
      # GstDiscoverer for duration/tracks). Nautilus links gstreamer plus
      # plugins-base/-bad, but that only puts them in its own runtime closure —
      # GStreamer never scans those dirs, hence "Ihrer Installation von
      # GStreamer fehlt ein Plugin" on every .mkv. Installing the plugin
      # packages here links their dirs into /run/current-system/sw/lib/
      # gstreamer-1.0, and GST_PLUGIN_PATH below makes them discoverable to
      # every GStreamer consumer (nautilus, portals, thumbnails). -good has
      # matroskademux, -libav the H.264/HEVC/AC-3 decoders. All five are
      # already in the system closure as dependencies, so this adds <1 MiB.
      pkgs.gst_all_1.gstreamer # gst-inspect/gst-launch for troubleshooting
      pkgs.gst_all_1.gst-plugins-base
      pkgs.gst_all_1.gst-plugins-good
      pkgs.gst_all_1.gst-plugins-bad
      pkgs.gst_all_1.gst-plugins-ugly
      pkgs.gst_all_1.gst-libav

      # Video thumbnails for Nautilus: the system shipped no .thumbnailer at
      # all (totem is disabled with core-apps), so video files only ever got
      # a generic icon. ffmpegthumbnailer reuses the ffmpeg libs already in
      # the closure (+0.4 MiB) and covers matroska/mp4/avi/webm via the same
      # ffmpeg demuxers mpv uses.
      pkgs.ffmpegthumbnailer
    ];

    # Additive list (GST_PLUGIN_PATH is scanned in addition to the default
    # path, unlike GST_PLUGIN_SYSTEM_PATH_1_0 which would replace it and hide
    # pipewire's plugin).
    sessionVariables.GST_PLUGIN_PATH = "/run/current-system/sw/lib/gstreamer-1.0";

    persistence."/persist/system" = {
      hideMounts = true;
      # Per-desktop entries are gated: gdm/colord have writers only under
      # GNOME (upstream gnome module), noctalia-greeter only under niri —
      # each attr persists exactly what it runs (audit 2026-11-26).
      # AccountsService stays shared: the greeter module enables it on niri
      # too. upower stays shared: GNOME enables it with powerManagement.
      directories = [
        "/etc/NetworkManager/system-connections"
        "/var/log"
        # btrfs-scrub keeps its status/resume position here (services.btrfs.
        # autoScrub); without persistence a scrub forgets progress on reboot.
        "/var/lib/btrfs"
        "/var/lib/bluetooth"
        "/var/lib/iwd"
        "/var/lib/nixos"
        "/var/lib/systemd"
        "/var/lib/tailscale"
        "/var/lib/upower"
        "/var/db/sudo/lectured"
        "/var/lib/libvirt"
        "/var/lib/AccountsService"
        "/var/lib/fwupd"
        {
          directory = "/var/lib/swap";
          mode = "0700";
        }
      ]
      ++ lib.optionals config.features.desktop-gnome.enable [
        "/var/lib/gdm"
        "/var/lib/colord"
      ]
      ++ lib.optionals config.features.desktop-niri.enable [
        # noctalia-greeter: the mutable sync.toml lives here (the shell
        # syncs wallpaper/palette/font/outputs into /var/lib/noctalia-greeter;
        # unmanaged by the greeter module). Without this the greeter loses
        # its synced look on every reboot (impermanence wipe).
        "/var/lib/noctalia-greeter"
      ];
      files = [
        "/etc/machine-id"
      ]
      # Derive from the openssh module's own key list so a new upstream
      # host-key type (26.11 adds the ML-DSA hybrid key) persists without
      # a second list to keep in sync. Without this the key regenerated on
      # every boot (impermanence wipes /etc).
      ++ map (k: {
        file = k.path;
        parentDirectory.mode = "0755";
      }) config.services.openssh.hostKeys
      ++ map (k: "${k.path}.pub") config.services.openssh.hostKeys;
    };

    persistence."/persist" = {
      hideMounts = true;
      allowTrash = true;
      users.${mainUser} = {
        directories = [
          "Schreibtisch"
          "Dokumente"
          "Downloads"
          "Musik"
          "Bilder"
          # "Öffentlich" would generate home-dk-Öffentlich.mount — systemd
          # rejects non-ASCII unit names ("not a valid unit name", journal
          # 2026-09-25 onward), so that bind never activated. The persisted
          # dir is the ASCII name; ~/.Öffentlich stays working as a symlink
          # to it (see home.nix).
          "public"
          "Vorlagen"
          "Videos"
          "nixos-config"
          # Agent-knowledge archive + history backup bundle. Local-only by
          # design: docs/ left the repo and was purged from its git history
          # (2026-11-29) — never re-commit it.
          "nixos-knowledge"
        ];
      };
    };
  };

  fileSystems = {
    "/persist".neededForBoot = true;
    "/nix".neededForBoot = true;
  };
}
