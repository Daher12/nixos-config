{
  config,
  lib,
  pkgs,
  mainUser,
  ...
}:

let
  cfg = config.features.virtualization;

  # RFC 1123 label: 1-63 chars, alphanumeric at both ends.
  hostnameLabel = lib.types.strMatching "[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?";

  ipv4Octet = "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9][0-9]|[0-9])";
  ipv4Address = lib.types.strMatching "${ipv4Octet}([.]${ipv4Octet}){3}";

  macAddress = lib.types.strMatching "[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}";
in
{
  options.features.virtualization = {
    enable = lib.mkEnableOption "libvirt/QEMU virtualization";

    spiceUSBRedirection = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable SPICE USB redirection on the host";
    };

    virtioWinIso = lib.mkOption {
      type = lib.types.bool;
      # Off by default: the ISO pins ~700 MB into EVERY system generation
      # while it is only needed during Windows installation (the installed
      # guest carries its drivers). Flip on temporarily for a fresh install.
      default = false;
      description = ''
        Expose the upstream virtio-win driver ISO (~700 MB in the system
        closure) as /var/lib/libvirt/images/virtio-win-nix.iso for Windows
        guests. Attach it as a CDROM during Windows installation so setup
        can load the virtio storage/network drivers. The -nix suffix keeps
        the cleanup rule from deleting a manually downloaded ISO.
      '';
    };

    guests = lib.mkOption {
      type =
        with lib.types;
        attrsOf (
          submodule (
            { name, ... }:
            {
              options = {
                name = lib.mkOption {
                  type = hostnameLabel;
                  default = name;
                  description = "Libvirt domain name for this guest";
                };

                desktopName = lib.mkOption {
                  type = lib.types.str;
                  default = name;
                  description = "Name shown in the desktop launcher";
                };

                description = lib.mkOption {
                  type = lib.types.str;
                  default = "Full Windows 11 desktop session via SPICE";
                  description = "Comment shown in the desktop launcher";
                };

                iconColor = lib.mkOption {
                  type = lib.types.str;
                  default = "#0078D4";
                  description = "Background color of the generated launcher icon";
                };

                badge = lib.mkOption {
                  type = with lib.types; nullOr str;
                  default = null;
                  description = ''
                    Optional short label drawn on the launcher icon (e.g. "WORK")
                    to distinguish guests at a glance.
                  '';
                };

                ip = lib.mkOption {
                  type = with lib.types; nullOr ipv4Address;
                  default = null;
                  description = ''
                    Optional fixed guest IPv4 address inside 192.168.122.0/24.
                    Allowed addresses are 192.168.122.2 through 192.168.122.99,
                    outside the dynamic DHCP range. Leave null for dynamic DHCP.
                  '';
                };

                mac = lib.mkOption {
                  type = with lib.types; nullOr macAddress;
                  default = null;
                  description = ''
                    Optional guest MAC address.
                    Set together with the guest ip if you want a DHCP reservation.
                    Must match the NIC MAC configured in virt-manager.
                  '';
                };
              };
            }
          )
        );
      default = { };
      description = "Windows guests to generate launchers and DHCP reservations for";
    };
  };

  config = lib.mkIf cfg.enable (
    let
      guestList = lib.attrValues cfg.guests;
      guestNames = map (guest: guest.name) guestList;
      guestIps = lib.filter (ip: ip != null) (map (guest: guest.ip) guestList);
      guestMacs = lib.filter (mac: mac != null) (map (guest: guest.mac) guestList);

      isUnique = list: builtins.length (lib.unique list) == builtins.length list;

      imagesPath = "/var/lib/libvirt/images";
      imageMountPoint =
        let
          mountPoints = lib.attrNames config.fileSystems;
          matching = lib.filter (
            mountPoint:
            mountPoint == "/" || mountPoint == imagesPath || lib.hasPrefix "${mountPoint}/" imagesPath
          ) mountPoints;
        in
        if matching == [ ] then
          "/"
        else
          lib.head (lib.sort (a: b: builtins.stringLength a > builtins.stringLength b) matching);
      imageFs = config.fileSystems.${imageMountPoint} or { };
      imageFsType = imageFs.fsType or null;

      guests = lib.mapAttrs (
        guestName: guest:
        let
          # let-bound (not rec): desktop's exec interpolates the launcher's
          # store path.
          launcher = pkgs.writeShellScriptBin guestName ''
            virsh="${pkgs.libvirt}/bin/virsh -c qemu:///system"
            viewer="${pkgs.virt-viewer}/bin/virt-viewer"

            # spice-gtk finds spice-client-glib-usb-acl-helper through $PATH,
            # and only the /run/wrappers/bin copy carries cap_fowner (needed
            # to ACL the usb node for the user). Pin it via the upstream env
            # override so USB redirection survives launchers that hand us a
            # minimal PATH (the retired lucid dock did — 2026-10-01 EPERM fix).
            ${lib.optionalString cfg.spiceUSBRedirection ''
              export SPICE_USB_ACL_BINARY="/run/wrappers/bin/spice-client-glib-usb-acl-helper"
            ''}

            if ! $virsh dominfo "${guest.name}" >/dev/null 2>&1; then
              echo "VM '${guest.name}' not found. Define it in virt-manager first." >&2
              exit 1
            fi

            state=$($virsh domstate "${guest.name}" 2>/dev/null | ${pkgs.coreutils}/bin/tr -d '[:space:]')

            # Each non-running branch must succeed before the viewer opens. A
            # failed start used to fall through to virt-viewer, which only said
            # "Virtual machine … is not running" and hid the real libvirt
            # error (2026-12-27).
            case "$state" in
              running) ;;
              paused)
                $virsh resume "${guest.name}" || exit 1
                ;;
              pmsuspended)
                $virsh dompmwakeup "${guest.name}" || exit 1
                ;;
              *)
                echo "Starting ${guest.name}..."
                if ! err=$($virsh start "${guest.name}" 2>&1); then
                  echo "$err" >&2
                  # No terminal when started from the desktop icon: surface the
                  # error as a notification as well.
                  ${pkgs.libnotify}/bin/notify-send -u critical \
                    "Could not start ${guest.name}" "$err" 2>/dev/null || true
                  exit 1
                fi
                echo "$err"
                ;;
            esac

            exec $viewer --full-screen --connect "qemu:///system" "${guest.name}"
          '';
        in
        {
          inherit launcher;

          icon = pkgs.writeTextFile {
            name = "${guestName}-icon";
            destination = "/share/icons/hicolor/256x256/apps/${guestName}.svg";
            text = ''
              <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256">
                <rect width="256" height="256" rx="32" fill="${lib.escapeXML guest.iconColor}"/>
                <g fill="#fff">
                  <rect x="28" y="28" width="100" height="100" rx="8"/>
                  <rect x="148" y="28" width="100" height="100" rx="8"/>
                  <rect x="28" y="148" width="100" height="100" rx="8"/>
                  <rect x="148" y="148" width="100" height="100" rx="8"/>
                </g>
                ${lib.optionalString (guest.badge != null) ''
                  <rect x="140" y="196" width="108" height="42" rx="12" fill="#1f2937"/>
                  <text x="194" y="224" font-family="sans-serif" font-size="26" font-weight="bold" fill="#fff" text-anchor="middle">${lib.escapeXML guest.badge}</text>
                ''}
              </svg>
            '';
          };

          desktop = pkgs.makeDesktopItem {
            name = guestName;
            inherit (guest) desktopName;
            comment = guest.description;
            exec = "${launcher}/bin/${guestName}";
            icon = guestName;
            terminal = false;
            categories = [
              "System"
              "Emulator"
            ];
          };
        }
      ) cfg.guests;

      guestPackages = lib.concatLists (
        lib.mapAttrsToList (_: guest: [
          guest.launcher
          guest.desktop
          guest.icon
        ]) guests
      );

      # pkgs.virtio-win installs the *extracted* ISO tree; .src is the
      # pristine upstream ISO, which is what virt-manager can attach as a CDROM.
      virtioWinIsoSrc = pkgs.virtio-win.src;

      dhcpReservations = lib.concatStrings (
        lib.mapAttrsToList (
          _: guest:
          lib.optionalString (
            guest.ip != null && guest.mac != null
          ) "<host mac='${guest.mac}' name='${guest.name}' ip='${guest.ip}'/>"
        ) cfg.guests
      );

      defaultNetworkXml = pkgs.writeText "libvirt-default-net.xml" ''
        <network>
          <name>default</name>
          <forward mode='nat'>
            <nat><port start='1024' end='65535'/></nat>
          </forward>
          <bridge name='virbr0' stp='on' delay='0'/>
          <ip address='192.168.122.1' netmask='255.255.255.0'>
            <dhcp>
              <range start='192.168.122.100' end='192.168.122.254'/>
              ${dhcpReservations}
            </dhcp>
          </ip>
        </network>
      '';
    in
    {
      assertions = [
        {
          assertion =
            imageFsType != "btrfs"
            || lib.elem "discard=async" (imageFs.options or [ ])
            || config.services.fstrim.enable;
          message = "features.virtualization: images on btrfs need discard=async or periodic fstrim so guest TRIM can reclaim space";
        }
        {
          assertion = isUnique guestNames;
          message = "features.virtualization: guest.name values must be unique";
        }
        {
          assertion = isUnique guestIps;
          message = "features.virtualization: fixed guest IP addresses must be unique";
        }
        {
          assertion = isUnique guestMacs;
          message = "features.virtualization: guest MAC addresses must be unique";
        }
        {
          assertion = lib.all (
            guest:
            guest.ip == null
            ||
              lib.take 3 (lib.splitString "." guest.ip) == [
                "192"
                "168"
                "122"
              ]
          ) guestList;
          message = "features.virtualization: fixed guest IP addresses must be inside 192.168.122.0/24";
        }
        {
          assertion = lib.all (
            guest:
            guest.ip == null
            || (
              let
                lastOctet = lib.toInt (lib.last (lib.splitString "." guest.ip));
              in
              lastOctet >= 2 && lastOctet <= 99
            )
          ) guestList;
          message = "features.virtualization: guest.ip last octet must be 2-99 (outside the DHCP pool)";
        }
        {
          assertion = lib.all (guest: guest.ip == null || guest.mac != null) guestList;
          message = "features.virtualization: guest.ip requires guest.mac (a DHCP reservation needs both)";
        }
      ];

      virtualisation = {
        libvirtd = {
          enable = true;
          # nixpkgs auto-derives the firewall backend: "nftables" when
          # networking.nftables.enable is true. That silent flip
          # (2026-09-13) broke this host's default-network NAT — guests
          # DHCP'd fine but had no internet ("connected, no internet",
          # observed 2026-09). Pin the long-proven iptables backend; its
          # iptables-nft rules live in separate tables/chains
          # (LIBVIRT_*) and coexist with inet nixos-fw, which only ever
          # replaces its own table.
          firewallBackend = "iptables";
          onBoot = "ignore";
          onShutdown = "shutdown";
          shutdownTimeout = 120;

          qemu = {
            package = pkgs.qemu_kvm;
            runAsRoot = false;
            swtpm.enable = true;
            vhostUserPackages = [ pkgs.virtiofsd ];
          };
        };

        spiceUSBRedirection.enable = cfg.spiceUSBRedirection;
      };

      programs.virt-manager.enable = true;

      environment.systemPackages =
        with pkgs;
        [
          # virt-manager comes from programs.virt-manager.enable above;
          # swtpm from virtualisation.libvirtd.qemu.swtpm.enable.
          virt-viewer
          remmina
          freerdp
          adwaita-icon-theme
        ]
        ++ guestPackages
        ++ lib.optionals cfg.spiceUSBRedirection [
          usbredir
        ];

      environment.variables.LIBVIRT_DEFAULT_URI = "qemu:///system";

      # The NixOS nftables firewall's input chain has policy drop and
      # only trusts lo/tailscale0 — DHCP/DNS guest→host traffic arriving
      # on virbr0 was dropped even though libvirt's own iptables chains
      # accept it: an ACCEPT in one nft table cannot override another
      # table's drop (guests "identifying → unidentified network",
      # observed 2026-09-30). Open the two ports the default network's
      # dnsmasq actually needs instead of blanket-trusting the bridge —
      # guests keep reaching ONLY DHCP and DNS on the host, nothing else.
      # Per-interface rules work with either NixOS firewall backend;
      # libvirtd.firewallBackend is independent. Behavior is pinned by
      # tests/virbr0-firewall.nix.
      networking.firewall.interfaces.virbr0 = {
        allowedUDPPorts = [
          53
          67
        ];
        allowedTCPPorts = [ 53 ];
      };

      users.users.${mainUser}.extraGroups = lib.mkAfter [
        "libvirtd"
        "kvm"
      ];

      # The NixOS libvirtd module does NOT add qemu-libvirtd to kvm. Without
      # it, QEMU (runAsRoot = false) cannot open /dev/kvm (0660 root:kvm)
      # and no VM starts (observed 2026-12-15). Do not remove.
      # Do not add "input" unless evdev passthrough is actually used:
      # it would give the VM read access to the host keyboard.
      users.users.qemu-libvirtd.extraGroups = [ "kvm" ];

      services.udev.extraRules = ''
        KERNEL=="kvm", GROUP="kvm", MODE="0660"
        SUBSYSTEM=="vfio", OWNER="root", GROUP="kvm", MODE="0660"
      '';

      security.polkit.extraConfig = ''
        polkit.addRule(function(action, subject) {
          if ((action.id == "org.libvirt.unix.manage" ||
               action.id == "org.libvirt.unix.monitor") &&
              subject.user == "${mainUser}" &&
              subject.active) {
            return polkit.Result.YES;
          }
        });
      '';

      systemd = {
        tmpfiles.rules = [
          "d /var/lib/libvirt/images 0775 root libvirtd - -"
        ]
        # +C only applies to files created after the attribute is set: existing
        # qcow2 images stay COW until they are recreated.
        ++ lib.optionals (imageFsType == "btrfs") [
          "h /var/lib/libvirt/images - - - - +C"
        ]
        ++ lib.optionals cfg.virtioWinIso [
          "L+ /var/lib/libvirt/images/virtio-win-nix.iso - - - - ${virtioWinIsoSrc}"
        ]
        ++ lib.optionals (!cfg.virtioWinIso) [
          "r /var/lib/libvirt/images/virtio-win-nix.iso - - - -"
        ];

        services.libvirtd.serviceConfig.LimitMEMLOCK = "infinity";

        # The default network is owned by this unit: manual edits made in
        # virt-manager are reverted by the drift check (15 min after boot,
        # then every 6 h). Put customizations in defaultNetworkXml instead.
        services.libvirt-default-network = {
          description = "Ensure libvirt default network exists and is active";
          after = [ "libvirtd.socket" ];
          requires = [ "libvirtd.socket" ];
          wantedBy = [ "multi-user.target" ];

          # RemainAfterExit deliberately off: a timer cannot re-run an active
          # oneshot (start on an active unit is a no-op), and the script is
          # read-only when the network is in sync.
          serviceConfig.Type = "oneshot";

          script =
            let
              virsh = "${pkgs.libvirt}/bin/virsh -c qemu:///system";
            in
            ''
              # Redefine only on real drift. `virsh net-dumpxml` emits
              # libvirt's canonical XML — it injects <uuid> and the bridge
              # <mac> and reformats whitespace — so a raw string compare
              # against the store file never matches. That made this unit
              # destroy+recreate the network at EVERY boot (and on every
              # nixpkgs-bump unit restart), unplugging the NIC of any
              # running guest: VMs randomly lost networking (observed
              # 2026-09). Normalize both sides before comparing.
              norm() { sed -e 's|<uuid>[^<]*</uuid>||' -e "s|<mac address='[^']*'/>||" | tr -d '[:space:]'; }
              new_xml=$(norm < ${defaultNetworkXml})
              if [ -n "$new_xml" ]; then
                networks=$(${virsh} net-list --all --name) || {
                  echo "libvirt-default-network: cannot list networks; not redefining blindly" >&2
                  exit 1
                }

                if ! printf '%s\n' "$networks" | grep -qx default; then
                  ${virsh} net-define ${defaultNetworkXml}
                else
                  if ! raw_current_xml=$(${virsh} net-dumpxml --inactive default 2>/dev/null); then
                    echo "libvirt-default-network: cannot read current XML; not redefining blindly" >&2
                    exit 1
                  fi
                  current_xml=$(printf '%s\n' "$raw_current_xml" | norm)
                  if [ -z "$current_xml" ]; then
                    echo "libvirt-default-network: empty current XML; not redefining blindly" >&2
                    exit 1
                  fi

                  if [ "$current_xml" != "$new_xml" ]; then
                    if active_domains=$(${virsh} list --name); then
                      if [ -n "$active_domains" ]; then
                        # Destroying the network would unplug active guests'
                        # NICs (running or paused) without re-attaching them.
                        # Defer the redefine to the next run instead (next
                        # boot / unit restart).
                        echo "libvirt-default-network: XML drift detected, but domains are active — deferring redefine" >&2
                      else
                        ${virsh} net-destroy default 2>/dev/null || true
                        ${virsh} net-undefine default 2>/dev/null || true
                        ${virsh} net-define ${defaultNetworkXml}
                      fi
                    else
                      echo "libvirt-default-network: cannot list active domains; not redefining blindly" >&2
                      exit 1
                    fi
                  fi
                fi
              fi
              ${virsh} net-autostart default >/dev/null 2>&1 || true
              if ! ${virsh} net-info default 2>/dev/null | grep -q "Active:.*yes"; then
                # Errors NOT swallowed: a failed net-start must show up in
                # the journal and mark the unit failed, instead of
                # silently leaving the network down until the next reboot.
                ${virsh} net-start default
              fi
            '';
        };

        timers.libvirt-default-network = {
          description = "Re-run libvirt default-network drift check (applies deferred redefines once no guests are running)";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "15min";
            OnUnitInactiveSec = "6h";
          };
        };
      };
    }
  );
}
