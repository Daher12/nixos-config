{
  config,
  lib,
  mainUser,
  ...
}:

let
  anonUid = toString config.users.users.${mainUser}.uid;
  anonGid = toString config.users.groups.${mainUser}.gid;
in
{
  # Single source for docker binds, Caddy targets and Prometheus scrapes.
  options.host.media.ports = lib.mkOption {
    type = lib.types.attrsOf lib.types.port;
    readOnly = true;
    default = {
      audiobookshelf = 13378;
      cadvisor = 8080;
      dockerMetrics = 9323;
      grafana = 3001;
      jellyfin = 8096;
      silo = 8090; # web -> container 8080
      siloHttps = 8443; # caddy's second HTTPS listener
    };
  };

  config = {
    # Export is world-scoped; the firewall is the access control.
    services.nfs.server = {
      enable = true;
      exports = ''
        /mnt/storage *(rw,async,crossmnt,fsid=0,no_subtree_check,root_squash,all_squash,anonuid=${anonUid},anongid=${anonGid})
      '';
    };
    networking.firewall.interfaces."tailscale0".allowedTCPPorts = [ 2049 ];
  };
}
