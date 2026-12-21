{
  pkgs,
  lib,
  config,
  ...
}:

let
  # Hardcoded tailnet MagicDNS zone — breaks silently if the tailnet is
  # ever renamed (no clean eval-time source; accepted literal).
  fqdn = "${config.networking.hostName}.tail6db26.ts.net";

  # --- Service Definitions (Single Source of Truth) ---
  # Ports come from roles.media.ports (shared with docker.nix binds and
  # monitoring.nix scrape targets); icon/title/description are caddy-local.
  # Services that CAN join the /<name>/ path scheme.
  proxiedServices = {
    jellyfin = {
      port = config.roles.media.ports.jellyfin;
      icon = "play-circle";
      title = "Jellyfin";
      description = "Legacy media server (pinned)";
      # healthEndpoint = the landing card's status-dot probe (main vhost).
      healthEndpoint = "/jellyfin/health";
    };
    audiobookshelf = {
      port = config.roles.media.ports.audiobookshelf;
      icon = "headphones";
      title = "Audiobookshelf";
      description = "Audiobooks and Podcast library";
      healthEndpoint = "/audiobookshelf/ping";
    };
    grafana = {
      port = config.roles.media.ports.grafana;
      icon = "bar-chart";
      title = "Grafana";
      description = "System monitoring and metrics";
      healthEndpoint = "/grafana/api/health";
      # Grafana is rooted at /grafana (serve_from_sub_path in
      # monitoring.nix) — keep the prefix, don't strip it.
      stripPrefix = false;
    };
  };

  # Services that cannot: Silo does not support sub-path hosting (upstream
  # docs: "use a dedicated hostname at its root"), so it gets its own HTTPS
  # listener on :siloHttps below, sharing the same hostname — and therefore
  # the same tailscale certificate, no second issuance. It still appears on
  # the landing page, with an absolute URL instead of a path.
  rootServices = {
    silo = {
      icon = "film";
      title = "Silo";
      description = "Media streaming: Movies, TV, and Kids";
      url = "https://${fqdn}:${toString config.roles.media.ports.siloHttps}/";
      # Ready endpoint exposed under the main vhost (see /silo-health).
      healthEndpoint = "/silo-health";
    };
  };

  # Landing-page inventory = proxied + root services.
  services = proxiedServices // rootServices;

  # Card order is explicit, not alphabetical: primary first, legacy last.
  servicesOrder = [
    "silo"
    "audiobookshelf"
    "grafana"
    "jellyfin"
  ];

  # --- Template Injection ---
  landingPage = pkgs.replaceVars ./landing.html {
    servicesJson = builtins.toJSON (
      map (
        name:
        let
          cfg = services.${name};
        in
        {
          inherit name;
          inherit (cfg)
            icon
            title
            description
            healthEndpoint
            ;
          url = cfg.url or "/${name}/";
        }
      ) servicesOrder
    );
  };

  # --- Caddy Config Generators ---
  mkRedirect = name: _: ''
    @redirect_${name} path /${name}
    redir @redirect_${name} /${name}/ 308
  '';

  # One proxied service's handle block. stripPrefix=false for services
  # rooted at their own path (Grafana: serve_from_sub_path in
  # monitoring.nix) — the flag decides the branch, not the name.
  # Two explicit branches instead of an optionalString line: an omitted
  # line mid-block would leave a blank line caddy fmt does not squeeze.
  mkHandle =
    name: cfg:
    if cfg.stripPrefix or true then
      ''
        handle /${name}/* {
          uri strip_prefix /${name}
          reverse_proxy http://127.0.0.1:${toString cfg.port}
        }
      ''
    else
      ''
        handle /${name}/* {
          reverse_proxy http://127.0.0.1:${toString cfg.port}
        }
      '';
in
{
  services.caddy = {
    enable = true;

    # Hardcoded tailnet MagicDNS zone — breaks silently if the tailnet is
    # ever renamed (no clean eval-time source; accepted literal).
    virtualHosts."${fqdn}".extraConfig = ''
      tls { get_certificate tailscale }
      header {
        X-Content-Type-Options "nosniff"
        -Server
      }

      # Health probe for the Silo landing card: Silo itself cannot be
      # path-hosted (see rootServices), but exposing just its ready
      # endpoint under the main vhost keeps the status dot honest.
      handle /silo-health {
        rewrite * /api/v1/ready
        reverse_proxy http://127.0.0.1:${toString config.roles.media.ports.silo}
      }

      # Generated Redirects (e.g., /jellyfin -> /jellyfin/)
      ${lib.concatStrings (lib.mapAttrsToList mkRedirect proxiedServices)}

      # Generated Proxy Handles
      ${lib.concatStrings (lib.mapAttrsToList mkHandle proxiedServices)}

      # Default: Landing Dashboard
      handle / {
        root * /etc/caddy
        try_files /landing.html
        file_server
      }

      # Everything else: an explicit 404 (with no matching handle Caddy
      # answers 200 with an empty body). Keep this the LAST handle — it
      # has no matcher and relies on its position to not shadow the rest.
      handle {
        respond "Not found" 404
      }
    '';

    # Silo: root-path-only upstream on its own port, same hostname —
    # the tailscale cert is per-hostname, so no second issuance. Caddy
    # passes range requests and websockets by default (Silo seeking and
    # live updates need both).
    virtualHosts."${config.networking.hostName}.tail6db26.ts.net:${toString config.roles.media.ports.siloHttps}".extraConfig =
      ''
        tls { get_certificate tailscale }
        header {
          X-Content-Type-Options "nosniff"
          -Server
        }
        reverse_proxy http://127.0.0.1:${toString config.roles.media.ports.silo}
      '';
  };

  environment.etc."caddy/landing.html".source = landingPage;

  # Allow Caddy to read Tailscale certs
  services.tailscale.permitCertUid = "caddy";
}
