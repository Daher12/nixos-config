{ config, pkgs, ... }:

let
  # Single source for the alertmanager→ntfy bridge port (webhook target
  # below + BRIDGE_PORT on the bridge service).
  bridgePort = 9095;

  alertRulesFile = (pkgs.formats.yaml { }).generate "alert-rules.yaml" {
    groups = [
      {
        name = "system_alerts";
        interval = "60s";
        rules = [
          {
            alert = "HighCPUUsage";
            expr = ''100 - (avg(rate(node_cpu_seconds_total{mode="idle"}[5m])) * 100) > 90'';
            for = "5m";
            labels.severity = "warning";
            annotations.summary = "CPU > 90% for 5m";
          }
          {
            alert = "HighMemoryUsage";
            expr = "100 * (1 - (node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)) > 90";
            for = "5m";
            labels.severity = "warning";
            annotations.summary = "Memory > 90% for 5m";
          }
          {
            alert = "LowDiskSpace";
            expr = ''100 - ((node_filesystem_avail_bytes{mountpoint="/mnt/storage"} * 100) / node_filesystem_size_bytes{mountpoint="/mnt/storage"}) > 90'';
            for = "10m";
            labels.severity = "critical";
            annotations.summary = "Storage < 10% free";
          }
          {
            alert = "LowRootDiskSpace";
            expr = ''100 - ((node_filesystem_avail_bytes{mountpoint="/"} * 100) / node_filesystem_size_bytes{mountpoint="/"}) > 85'';
            for = "10m";
            labels.severity = "warning";
            annotations.summary = "Root < 15% free";
          }
          {
            # Any scrape target (node, cadvisor, docker). Watching cadvisor
            # only left the node exporter unwatched — when it dies, every
            # node_* rule below goes silently blind.
            alert = "TargetDown";
            expr = "up == 0";
            for = "2m";
            labels.severity = "critical";
            annotations.summary = ''Scrape target "{{ $labels.job }}" down for 2m'';
          }
          {
            alert = "HighIOWait";
            expr = ''avg(rate(node_cpu_seconds_total{mode="iowait"}[5m])) * 100 > 50'';
            for = "5m";
            labels.severity = "warning";
            annotations.summary = "I/O wait > 50%";
          }
          {
            # The mergerfs LowDiskSpace above only sees the aggregate: with
            # moveonenospc, one full data disk is invisible until
            # minfreespace=20G is exhausted cluster-wide. Watch each disk.
            alert = "MediaDiskAlmostFull";
            expr = ''100 - ((node_filesystem_avail_bytes{mountpoint=~"/mnt/disk[12]"} * 100) / node_filesystem_size_bytes{mountpoint=~"/mnt/disk[12]"}) > 90'';
            for = "10m";
            labels.severity = "warning";
            annotations.summary = "Data disk {{ $labels.mountpoint }} < 10% free (mergerfs aggregate hides this)";
          }
          {
            # An unmounted disk leaves NO series, so the two disk rules above
            # are blind to it. absent() keeps only equality-matcher labels,
            # hence one absent() per mountpoint. The `and` keeps this rule
            # quiet while the node exporter itself is down (TargetDown
            # covers that case).
            alert = "DataDiskMissing";
            expr = ''(absent(node_filesystem_size_bytes{mountpoint="/mnt/disk1"}) or absent(node_filesystem_size_bytes{mountpoint="/mnt/disk2"}) or absent(node_filesystem_size_bytes{mountpoint="/mnt/storage"})) and on() up{job="node"} == 1'';
            for = "10m";
            labels.severity = "critical";
            annotations.summary = "{{ $labels.mountpoint }} is not mounted (no filesystem series for 10m)";
          }
          {
            # Crash loops and Restart= limbo. The container units run with
            # Restart=always and RestartSec=100ms (docker.nix containerUnit):
            # a failing unit is `activating (auto-restart)` or briefly
            # `active`, and `state="failed"` only sticks once the start limit
            # trips — a 30s scrape never sees it. So watch for "not active".
            # network-jellyfin is a oneshot with RemainAfterExit (active).
            # image-refresh is a oneshot that is `inactive` between runs, so
            # it must NOT be in this list (it has its own rule below).
            alert = "DockerUnitNotActive";
            expr = ''node_systemd_unit_state{name=~"docker-(audiobookshelf|silo|cadvisor|network-jellyfin)[.]service",state="active"} == 0'';
            for = "5m";
            labels.severity = "critical";
            annotations.summary = "Docker unit {{ $labels.name }} not active for 5m";
          }
          {
            # oneshot with Restart=no: a failed run stays `failed` until the
            # next activation of docker-image-refresh.timer.
            # [.] not \.: in a double-quoted PromQL string "\." is an
            # unknown escape — promtool rejects it. The character class
            # matches a literal dot.
            alert = "DockerUnitFailed";
            expr = ''node_systemd_unit_state{name=~"docker-image-refresh[.]service",state="failed"} == 1'';
            for = "5m";
            labels.severity = "critical";
            annotations.summary = "Docker unit {{ $labels.name }} failed (stays failed until the next run)";
          }
          {
            # A container that crashes slower than the start limit (10
            # starts / 300s) is `active` again between crashes, so "not
            # active" never holds for 5m. Needs the restarts flag in
            # extraFlags. systemd counts automatic restarts only, not
            # `systemctl restart`.
            alert = "DockerUnitRestartLoop";
            expr = ''increase(node_systemd_service_restart_total{name=~"docker-(audiobookshelf|silo|cadvisor)[.]service"}[30m]) > 3'';
            labels.severity = "warning";
            annotations.summary = "Docker unit {{ $labels.name }} restart-looping (4+ restarts in 30m)";
          }
          {
            # The GPU collector deletes its .prom file when intel_gpu_top
            # yields nothing (see gpuMetricsScript). Same `and` guard as
            # DataDiskMissing.
            alert = "GpuMetricsMissing";
            expr = ''absent(intel_gpu_busy_percent) and on() up{job="node"} == 1'';
            for = "10m";
            labels.severity = "warning";
            annotations.summary = "intel_gpu_top collector produced no data for 10m (GPU panel is blind, not idle)";
          }
        ];
      }
    ];
  };

  gpuMetricsScript = pkgs.writeShellScript "collect-gpu-metrics" ''
    set -uo pipefail
    export LC_ALL=C

    TMPFILE=/var/lib/prometheus-node-exporter/intel_gpu.prom.tmp
    OUTFILE=/var/lib/prometheus-node-exporter/intel_gpu.prom

    ${pkgs.coreutils}/bin/timeout 7s ${pkgs.intel-gpu-tools}/bin/intel_gpu_top -l -s 1000 -n 6 2>/dev/null \
      | ${pkgs.gawk}/bin/awk '
        # intel_gpu_top -l output (v2.3+): 22 fields per data line
        # $7=Render%, $13=Video%, $16=VideoEnhance%
        NF >= 16 && $1 ~ /^[0-9]+$/ {
          render_sum  += $7; video_sum += $13; enhance_sum += $16; samples++
        }
        END {
          # No data lines = intel_gpu_top produced nothing (no PMU access,
          # timeout, kernel regression). Emit nothing and fail, so the caller
          # drops the stale file — a published 0 would read as "idle GPU".
          if (samples == 0)
            exit 1
          ravg = render_sum / samples
          vavg = video_sum / samples
          eavg = enhance_sum / samples
          busy = ravg
          if (vavg > busy) busy = vavg
          if (eavg > busy) busy = eavg
          printf "intel_gpu_engine_busy_percent{engine=\"render\"} %.2f\n", ravg
          printf "intel_gpu_engine_busy_percent{engine=\"video\"} %.2f\n", vavg
          printf "intel_gpu_engine_busy_percent{engine=\"videoenhance\"} %.2f\n", eavg
          printf "intel_gpu_busy_percent %.2f\n", busy
          print "intel_gpu_build_info{version=\"${pkgs.intel-gpu-tools.version}\"} 1"
        }
      ' > "$TMPFILE" || true

    if [ -s "$TMPFILE" ]; then
      mv "$TMPFILE" "$OUTFILE"
      chmod 644 "$OUTFILE"
    else
      # Delete the last good file too: a stale series (or zeros) looks like
      # an idle GPU. No series at all is what GpuMetricsMissing alerts on.
      rm -f "$TMPFILE" "$OUTFILE"
    fi
  '';
in
{
  sops = {
    secrets = {
      # First run only (Grafana docs: "Set once on first-run"): changing the
      # secret and restarting grafana does NOT change the password. Rotate
      # with `grafana cli admin reset-admin-password` on the host instead.
      "grafana_admin_password" = {
        restartUnits = [ "grafana.service" ];
      };
      "ntfy_url" = {
        restartUnits = [ "alertmanager-ntfy-bridge.service" ];
      };
      # Replaces the old in-file secret_key literal (audit 2026-11-26) —
      # AGENTS.md: secrets never go into plain files. Side file, NOT the
      # default nix-media.yaml (still encrypted to the retired operator
      # key, so it can't be edited until the SOPS_RUNBOOK §3 re-encryption).
      # owner=grafana: the service itself expands the secret via
      # $__file{} below, so IT must be able to read the rendered file.
      # ORDER MATTERS: add the key with
      #   sops secrets/hosts/nix-media-silo.yaml   (add: grafana_secret_key)
      # BEFORE the first switch/deploy that carries this change. Rotation is
      # REQUIRED (the old literal — the Grafana docs sample value — is in
      # git history); it invalidates sessions and re-encrypts datasource
      # secrets, so datasource passwords must be re-entered afterwards.
      "grafana_secret_key" = {
        sopsFile = ../../secrets/hosts/nix-media-silo.yaml;
        owner = "grafana";
        restartUnits = [ "grafana.service" ];
      };
    };

    templates."grafana-env" = {
      content = ''
        GF_SECURITY_ADMIN_PASSWORD=${config.sops.placeholder.grafana_admin_password}
      '';
    };
  };

  services = {
    prometheus = {
      enable = true;
      # Pinned explicitly (equals the upstream default): the ntfy bridge
      # and alertmanager target literal "127.0.0.1:9090".
      port = 9090;
      listenAddress = "127.0.0.1";
      retentionTime = "30d";
      globalConfig = {
        scrape_interval = "30s";
        evaluation_interval = "30s";
        external_labels = {
          monitor = "nix-media";
          environment = "production";
        };
      };
      ruleFiles = [ alertRulesFile ];
      alertmanagers = [
        {
          static_configs = [ { targets = [ "127.0.0.1:9093" ]; } ];
        }
      ];
      scrapeConfigs = [
        {
          job_name = "node";
          scrape_interval = "30s";
          static_configs = [
            {
              targets = [ "127.0.0.1:${toString config.services.prometheus.exporters.node.port}" ];
              labels.instance = "nix-media";
            }
          ];
        }
        {
          job_name = "cadvisor";
          scrape_interval = "60s";
          static_configs = [
            {
              targets = [ "127.0.0.1:${toString config.roles.media.ports.cadvisor}" ];
              labels.instance = "nix-media";
            }
          ];
        }
        {
          job_name = "docker";
          scrape_interval = "120s";
          static_configs = [
            {
              targets = [ "127.0.0.1:${toString config.roles.media.ports.dockerMetrics}" ];
              labels.instance = "nix-media";
            }
          ];
        }
      ];
      exporters.node = {
        enable = true;
        port = 9100;
        enabledCollectors = [
          "cpu"
          "diskstats"
          "filesystem"
          "loadavg"
          "meminfo"
          "netdev"
          "stat"
          "systemd"
          "textfile"
          "uname"
          "xfs"
        ];
        extraFlags = [
          "--collector.textfile.directory=/var/lib/prometheus-node-exporter"
          # node_systemd_service_restart_total — DockerUnitRestartLoop needs it.
          "--collector.systemd.enable-restarts-metrics"
          "--collector.disable-defaults"
        ];
      };

      alertmanager = {
        enable = true;
        # Pinned explicitly (equals the upstream default): prometheus's
        # alertmanager target literal below is "127.0.0.1:9093".
        port = 9093;
        listenAddress = "127.0.0.1";
        configuration = {
          global.resolve_timeout = "5m";
          route = {
            receiver = "ntfy";
            group_by = [
              "alertname"
              "severity"
            ];
            group_wait = "30s";
            group_interval = "5m";
            repeat_interval = "4h";
            routes = [
              {
                # matchers, not the deprecated `match` key (Alertmanager
                # >= 0.22 accepts it but logs deprecation warnings).
                matchers = [ ''severity="critical"'' ];
                receiver = "ntfy";
                repeat_interval = "1h";
              }
            ];
          };
          receivers = [
            {
              name = "ntfy";
              webhook_configs = [
                {
                  url = "http://127.0.0.1:${toString bridgePort}/alert";
                  send_resolved = true;
                }
              ];
            }
          ];
        };
      };
    };
    grafana = {
      enable = true;
      settings = {
        server = {
          http_port = config.roles.media.ports.grafana;
          http_addr = "127.0.0.1";
          # %(domain)s defaults to localhost, which made root_url compose
          # https://localhost/grafana for share links — pin the MagicDNS
          # name caddy.nix serves the vhost under (same zone literal).
          domain = "nix-media.tail6db26.ts.net";
          root_url = "%(protocol)s://%(domain)s/grafana";
          serve_from_sub_path = true;
          enable_gzip = true;
        };
        security = {
          admin_user = "admin";
          # The 26.05 grafana module asserts a non-null secret_key; the VALUE
          # is sops-managed via Grafana's file-provider ($__file{} expands
          # at startup — the module's own recommendation for this).
          secret_key = "$__file{${config.sops.secrets."grafana_secret_key".path}}";
          allow_embedding = false;
          cookie_secure = true;
          cookie_samesite = "lax";
          disable_gravatar = true;
        };
        users = {
          allow_sign_up = false;
          default_theme = "dark";
        };
        # Intentional: dashboards open from the landing page without a login
        # (read-only Viewer). Remove the block to require a login instead.
        "auth.anonymous" = {
          enabled = true;
          org_name = "Main Org.";
          org_role = "Viewer";
        };
        dashboards.default_home_dashboard_path = "/etc/grafana/dashboards/system-overview.json";
      };

      provision = {
        enable = true;
        datasources.settings.datasources = [
          {
            name = "Prometheus";
            type = "prometheus";
            access = "proxy";
            url = "http://127.0.0.1:9090";
            isDefault = true;
            uid = "prometheus-ds";
          }
        ];
        dashboards.settings.providers = [
          {
            name = "default";
            type = "file";
            disableDeletion = true;
            updateIntervalSeconds = 60;
            allowUiUpdates = false;
            options.path = "/etc/grafana/dashboards";
          }
        ];
      };
    };
  };

  systemd = {
    services = {
      alertmanager-ntfy-bridge =
        let
          bridgeScript = pkgs.writeScript "alertmanager-ntfy-bridge" ''
            #!${pkgs.python3.interpreter}
            ${builtins.readFile ./alertmanager-ntfy-bridge.py}
          '';
        in
        {
          description = "Alertmanager to ntfy webhook bridge";
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];
          environment.BRIDGE_PORT = toString bridgePort;
          serviceConfig = {
            Type = "simple";
            Restart = "always";
            RestartSec = "5s";
            DynamicUser = true;
            MemoryMax = "64M";
            # Same sandbox set as the ntfy units / docker-network-jellyfin —
            # was the only custom unit with zero hardening (audit 2026-11-18).
            NoNewPrivileges = true;
            PrivateTmp = true;
            ProtectSystem = "strict";
            ProtectHome = "read-only";
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectControlGroups = true;
            RestrictSUIDSGID = true;
            LoadCredential = [ "ntfy_url:${config.sops.secrets.ntfy_url.path}" ];
            ExecStart = "${bridgeScript}";
          };
        };

      prometheus.serviceConfig = {
        MemoryMax = "512M";
        MemoryHigh = "384M";
        CPUQuota = "50%";
        CPUWeight = 100;
        IOWeight = 100;
        TasksMax = 512;
        Nice = 10;
      };
      prometheus-node-exporter.serviceConfig = {
        MemoryMax = "128M";
        MemoryHigh = "96M";
        CPUQuota = "20%";
        CPUWeight = 50;
        TasksMax = 64;
        Nice = 15;
      };
      alertmanager.serviceConfig = {
        MemoryMax = "128M";
        CPUQuota = "10%";
        Nice = 10;
      };
      grafana.serviceConfig = {
        EnvironmentFile = config.sops.templates."grafana-env".path;
        MemoryMax = "384M";
        MemoryHigh = "320M";
        CPUQuota = "30%";
        CPUWeight = 100;
        TasksMax = 256;
        Nice = 5;
      };
      intel-gpu-metrics = {
        description = "Intel GPU Metrics Collector";
        # Root is required: intel_gpu_top needs perf/drm access. Writes go
        # only to StateDirectory (rw bind-mounted even under ProtectSystem).
        serviceConfig = {
          Type = "oneshot";
          User = "root";
          StateDirectory = "prometheus-node-exporter";
          StateDirectoryMode = "0755";
          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectSystem = "strict";
          ProtectHome = "read-only";
          TimeoutStartSec = "8s";
          MemoryMax = "32M";
          CPUQuota = "10%";
          Nice = 19;
          ExecStart = "${gpuMetricsScript}";
        };
      };
    };

    timers = {
      intel-gpu-metrics = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "15s";
          OnUnitActiveSec = "60s";
        };
      };
    };
  };

  environment.etc."grafana/dashboards/system-overview.json".source =
    ./dashboards/system-overview.json;
}
