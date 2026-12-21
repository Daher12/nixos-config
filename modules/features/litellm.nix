# LiteLLM API gateway — OpenAI-compatible proxy for AI clients.
#
# Point tools at http://127.0.0.1:4001 (or the host's tailscale IP when
# listenAddress is exposed) instead of provider endpoints; provider routing
# changes stay inside the LiteLLM config. Disabled by default: enabling
# requires a real config file (model list + master key) that carries no
# secrets in this repo.
#
# Secret provisioning (sops-nix): sops renders secrets root:root 0400 by
# default, which a DynamicUser service cannot read. The config is therefore
# passed through systemd LoadCredential, which copies it readable-by-service
# into /run/credentials/. Operator steps:
#   1. add the YAML content as `litellm_config` to secrets/hosts/<host>.yaml
#   2. wire the secret, e.g. in the host module:
#        sops.secrets."litellm_config" = {
#          sopsFile = ...;  # or rely on features.sops defaults
#        };
#        features.litellm = {
#          enable = true;
#          configFile = config.sops.secrets."litellm_config".path;
#        };
#   3. switch. (A plain static path outside the store also works — that is
#      what the VM test uses.)
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.features.litellm;
in
{
  options.features.litellm = {
    enable = lib.mkEnableOption "LiteLLM API gateway";

    port = lib.mkOption {
      type = lib.types.port;
      default = 4001;
      description = "TCP port the gateway listens on.";
    };

    listenAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      example = "0.0.0.0";
      description = ''
        Address the gateway binds to. The default keeps it loopback-only;
        "0.0.0.0" exposes it on every interface — pair that with a firewall
        that only admits the intended source (e.g. nix-media: tailscale0 is
        the only trusted interface, everything else stays dropped).
      '';
    };

    configFile = lib.mkOption {
      # inStore = false: a ./config.yaml literal would be copied into the
      # world-readable store — the type rejects store paths.
      type = lib.types.nullOr (
        lib.types.pathWith {
          inStore = false;
          absolute = true;
        }
      );
      default = null;
      example = "/run/secrets/litellm_config";
      description = ''
        Path to the litellm config.yaml, outside the Nix store. Required when
        enable = true. Fed to the service via systemd LoadCredential (i.e.
        copied readable-by-service to /run/credentials/), so a sops-rendered
        root-owned 0400 file works despite DynamicUser.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.configFile != null;
        message = "features.litellm.enable requires features.litellm.configFile (sops-rendered or static).";
      }
    ];

    systemd.services.litellm = {
      description = "LiteLLM API gateway";
      after = [ "network.target" ];
      wantedBy = [ "multi-user.target" ];
      # DynamicUser defaults HOME to "/" — litellm wants a writable home.
      environment = {
        HOME = "/var/lib/litellm";
      };

      serviceConfig = {
        ExecStart = lib.concatStringsSep " " [
          "${lib.getExe pkgs.litellm}"
          "--config \${CREDENTIALS_DIRECTORY}/litellm-config"
          "--host ${cfg.listenAddress}"
          "--port ${toString cfg.port}"
        ];
        # systemd expands $CREDENTIALS_DIRECTORY itself; the source file may be
        # root:root 0400 (sops default) — LoadCredential bridges that.
        LoadCredential = [ "litellm-config:${cfg.configFile}" ];
        DynamicUser = true;
        StateDirectory = "litellm";
        # Hardening = upstream services.litellm's list (nixos/modules/services/
        # misc/litellm.nix, exercised by nixos/tests/litellm.nix) plus
        # CapabilityBoundingSet/PrivateDevices/ProcSubset/SystemCallFilter.
        # DynamicUser already implies ProtectSystem=strict, PrivateTmp,
        # NoNewPrivileges and RestrictSUIDSGID (systemd.exec(5)); ProtectHome
        # is upgraded from the implied read-only to fully hidden.
        # RestrictAddressFamilies limits socket FAMILIES (Unix + IPv4/IPv6),
        # not interfaces.
        CapabilityBoundingSet = [ "" ];
        PrivateDevices = true;
        PrivateUsers = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        PrivateTmp = true;
        NoNewPrivileges = true;
        LockPersonality = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
          "~@privileged"
        ];
        UMask = "0077";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        Restart = "on-failure";
        RestartSec = 5;
      };
    };
  };
}
