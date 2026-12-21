{
  config,
  lib,
  mainUser,
  pkgs,
  ...
}:

let
  cfg = config.core.users;
  sopsEnabled = config.features.sops.enable;
in
{
  options.core.users = {
    sudoTimeout = lib.mkOption {
      type = lib.types.int;
      # Halved from 30 in the 2026-11-15 audit: per-tty tickets +
      # wheelNeedsPassword remain the mitigations, and 15 min still covers
      # chained admin commands in one terminal.
      default = 15;
      description = "Sudo password timeout in minutes";
    };
    description = lib.mkOption {
      type = lib.types.str;
      default = "User";
      description = "User full name";
    };
    defaultShell = lib.mkOption {
      type = lib.types.enum [
        "fish"
        "zsh"
        "bash"
      ];
      default = "fish";
      description = "Default shell for main user";
    };
    zsh = {
      theme = lib.mkOption {
        type = lib.types.str;
        default = "agnoster";
        description = "Oh-My-Zsh theme";
      };
    };
    authorizedKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        SSH public keys authorized for the main user. Additive by design:
        NixOS writes them to /etc/ssh/authorized_keys.d/$USER (which sshd
        reads in addition to ~/.ssh/authorized_keys), so imperative keys
        keep working.
      '';
    };
  };

  config = {
    # With mutableUsers = false, a main user with neither sops-provided nor
    # explicitly set credentials simply cannot log in — fail the eval
    # loudly instead of producing an unloginable system.
    assertions = [
      {
        assertion =
          sopsEnabled
          || lib.any (v: v != null) (
            map (k: config.users.users.${mainUser}.${k}) [
              "password"
              "hashedPassword"
              "initialPassword"
              "initialHashedPassword"
              "hashedPasswordFile"
            ]
          );
        message = "core.users: features.sops is disabled and no password option is set for ${mainUser}; with users.mutableUsers = false this creates a user that cannot log in. Enable features.sops or set users.users.${mainUser}.hashedPasswordFile.";
      }
    ];

    sops.secrets = lib.mkIf sopsEnabled {
      "${mainUser}_password_hash" = {
        neededForUsers = true;
      };
    };

    users = {
      mutableUsers = false;

      users.${mainUser} = {
        isNormalUser = true;
        inherit (cfg) description;
        group = mainUser;
        hashedPasswordFile = lib.mkIf sopsEnabled config.sops.secrets."${mainUser}_password_hash".path;
        shell = pkgs.${cfg.defaultShell};
        openssh.authorizedKeys.keys = cfg.authorizedKeys;
        # audio/input deliberately NOT listed (2026-12-10 review): PipeWire
        # needs no audio group, and `input` lets any process running as this
        # user read all keystrokes even on Wayland. Real consumers add it
        # per-consumer — e.g. libvirt evdev passthrough in
        # modules/features/virtualization.nix. `render` dropped 2026-12-19:
        # it grants nothing — every group-render device node (renderD*, kfd,
        # accel) is mode 0666 (systemd 50-udev-default.rules), and card*
        # access comes from the video group / logind's seat ACL.
        extraGroups = [
          "networkmanager"
          "wheel"
          "video"
        ];
      };

      groups.${mainUser} = { };
    };

    security.sudo = {
      # true is the upstream default — kept as an explicit pin: it is one of
      # the two sudo mitigations named at sudoTimeout above.
      wheelNeedsPassword = true;
      # Per-tty tickets stay enabled (the default): one successful sudo
      # must not unlock every terminal for the timeout window.
      extraConfig = ''
        Defaults timestamp_timeout=${toString cfg.sudoTimeout}
      '';
    };

    programs = {
      fish.enable = lib.mkDefault (cfg.defaultShell == "fish");
      zsh = lib.mkIf (cfg.defaultShell == "zsh") {
        enable = true;
        # enableCompletion not set: true is the upstream zsh module default.
        autosuggestions.enable = true;
        syntaxHighlighting.enable = true;
        histSize = 10000;
        ohMyZsh = {
          enable = true;
          inherit (cfg.zsh) theme;
        };
      };
    };
  };
}
