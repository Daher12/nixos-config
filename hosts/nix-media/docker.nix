{
  pkgs,
  lib,
  config,
  mainUser,
  ...
}:

let
  # --- HOST CONFIGURATION ---
  # Hardware GIDs, pinned declaratively in hosts/nix-media/default.nix
  # (users.groups.{video,render}.gid) so allocation drift can't silently
  # break QSV (permission denied on /dev/dri/renderD128).
  renderGid = toString config.users.groups.render.gid;
  videoGid = toString config.users.groups.video.gid;

  # ID mapping: the main user's uid/gid, pinned in hosts/nix-media/default.nix
  # (media.nix reuses them as the NFS anon ids)
  uid = toString config.users.users.${mainUser}.uid;
  gid = toString config.users.groups.${mainUser}.gid;

  # Fleet service ports (host.media.ports — single source with monitoring.nix
  # scrape targets and caddy.nix proxy targets). Container-side ports in the
  # mappings below are image-fixed literals.
  portCfg = config.host.media.ports;

  # Service Configuration
  tz = config.time.timeZone;

  images = {
    # PINNED legacy fallback (2026-12-01): Silo is the primary media server.
    # Jellyfin stays on the release it ran when demoted — 12.4.0, LSIO build
    # 12.4ubu2604-ls60, live-verified: the running image's repo digest
    # (sha256:b1004453…) equals this tag's index digest, and `latest` has
    # already moved on to ls61. It is NOT in docker-image-refresh, so Sunday
    # 03:00 never pulls or bounces it; bump this tag deliberately.
    # The DB has been on the 12.x schema since 2026-09-11 — 10.x is NOT a
    # rollback path. X-major releases carry breaking changes + a manual
    # upgrade process (backup first!); Y releases are bugfix-only per
    # Jellyfin's versioning policy.
    jellyfin = "lscr.io/linuxserver/jellyfin:12.4ubu2604-ls60";
    audiobookshelf = "ghcr.io/advplyr/audiobookshelf:latest";
    cadvisor = "gcr.io/cadvisor/cadvisor:latest";
    # Silo — primary media server since 2026-12-01 (won the A/B trial vs
    # Jellyfin). :latest rides the weekly refresh like the others; upstream
    # also tags per-build "build-N" if a release ever needs pinning. The DB
    # lives inside the image's /config — pin + dump before any major
    # PostgreSQL jump (see upstream docker docs).
    silo = "ghcr.io/silo-server/silo-server:latest";
  };

  dockerNetwork = {
    name = "jellyfin";
    subnet = "172.18.0.0/16";
  };

  # Units on the shared docker network (was spelled out twice each in the
  # network unit's before/requiredBy).
  consumers = [
    "docker-jellyfin.service"
    "docker-audiobookshelf.service"
  ];

  storagePath = "/mnt/storage";
  dockerPath = "/home/${mainUser}/docker";
  jellyfinCachePath = "/var/cache/jellyfin";
  # Silo (primary): RAM-backed transcode/download scratch at 6G — the old
  # Jellyfin budget, since 4K transcodes need ~2-3GB per session. Jellyfin
  # keeps a 4G tmpfs as the fallback; both draw on the same RAM budget
  # (spill is swap). Drop to a disk-backed dir under dockerPath if memory
  # pressure shows up.
  siloCachePath = "/var/cache/silo";
  # Pre-update database copies written by docker-image-refresh before Silo
  # moves to a new image (the bundled PostgreSQL lives in /config). Under
  # /var/lib on purpose, NOT /home/dk/docker/silo: that chain flips
  # dk-owned → root-owned mid-path, and systemd-tmpfiles REFUSES to create
  # root-owned entries across such an unsafe path transition (hit live
  # 2026-12-22). /var/lib is all-root, on the same 331G ext4, and this host
  # has no impermanence, so the copies survive reboots with no extra
  # persistence config.
  siloBackupPath = "/var/lib/silo-backups";

  # Policy shared by the four docker-* container units. startLimit* are
  # top-level [Unit] keys — systemd ignores them in [Service]. Restart is
  # forced to always: the oci-containers module plain-sets on-failure, under
  # which a container that exits 0 stays down until a restart.
  containerUnit = {
    startLimitBurst = 10;
    startLimitIntervalSec = 300;
    serviceConfig.Restart = lib.mkForce "always";
  };
  # Both data disks are nofail: without this gate a failed/late mount lets
  # dockerd auto-create the bind sources as empty dirs on the root FS and
  # the containers boot with empty libraries.
  storageGate = {
    unitConfig.RequiresMountsFor = [ "/mnt/storage" ];
  };
in
{
  virtualisation = {
    docker = {
      enable = true;
      autoPrune = {
        enable = true;
        flags = [
          "--all"
          "--force"
        ];
      };
      # live-restore: containers survive daemon restarts/rebuilds.
      # No json-file log-opts on purpose: NixOS defaults log-driver to
      # "journald", so container stdout is already capped by the host's
      # journald config in default.nix (SystemMaxUse=500M etc.) — and
      # max-size/max-file are json-file-only opts that CRASH dockerd at
      # start ("unknown log opt for journald driver"; caught by the
      # nix-media-pipeline VM test 2026-10-31).
      daemon.settings = {
        "metrics-addr" = "127.0.0.1:${toString portCfg.dockerMetrics}";
        "live-restore" = true;
      };
    };

    oci-containers = {
      backend = "docker";
      containers = {
        jellyfin = {
          image = images.jellyfin;
          environment = {
            # 2026-09-19: DOCKER_MODS (intro-skipper docker-mod) removed.
            # ghcr.io answers 403 DENIED for the mod image since ~2026-09-12
            # — the project dropped it; the install method is now the
            # version-aware plugin repository manifest
            # (https://intro-skipper.org/manifest.json). The plugin itself
            # persists in /config/data/plugins ("Intro Skipper" 12.0.4.0)
            # and loads without the mod. Jellyfin is PINNED (see
            # images.jellyfin) and no longer auto-updates — when this tag is
            # deliberately bumped, update the plugin via its repository in
            # the dashboard.
            PGID = gid;
            PUID = uid;
            TZ = tz;
            LIBVA_DRIVER_NAME = "iHD";
            # N100 QSV tuning for 4K transcodes
            JELLYFIN_FFmpeg__probesize = "100000000";
            JELLYFIN_FFmpeg__analyzeduration = "100000000";
          };
          volumes = [
            "${dockerPath}/jellyfin/config:/config"
            "${jellyfinCachePath}/cache:/config/cache"
            "${jellyfinCachePath}/transcode:/config/transcode"
            "${storagePath}/movies:/data/movies:ro"
            "${storagePath}/shows:/data/shows:ro"
            "${storagePath}/kinder:/data/kinder:ro"
          ];
          # 0.0.0.0 is deliberate: two LAN devices (without tailscale) call
          # Jellyfin directly on :8096. Docker's DNAT never traverses the
          # nftables INPUT chain, so this one port is LAN-open by design —
          # everything else on this host stays tailnet-only.
          ports = [ "${toString portCfg.jellyfin}:8096" ];
          extraOptions = [
            "--network=${dockerNetwork.name}"
            "--device=/dev/dri:/dev/dri"
            "--group-add=${renderGid}"
            "--cpus=2.0"
            "--shm-size=2g"
            "--pids-limit=1000"
            # Server serves at / (BaseUrl env is not applied; Caddy's
            # strip_prefix makes /jellyfin/ work) — probe the root health
            # endpoint, not /jellyfin/health (always 404 → permanent
            # "unhealthy" badge).
            "--health-cmd=curl -fsS http://localhost:8096/health || exit 1"
            "--health-interval=60s"
            "--health-retries=4"
            "--health-timeout=10s"
            "--group-add=${videoGid}"
            # Demoted fallback: OOM-kill candidate (unit OOMScoreAdjust=500
            # never reached the container's own cgroup).
            "--oom-score-adj=500"
          ];
        };

        audiobookshelf = {
          image = images.audiobookshelf;
          environment = {
            AUDIOBOOKSHELF_UID = uid;
            AUDIOBOOKSHELF_GID = gid;
            TZ = tz;
          };
          volumes = [
            "${dockerPath}/audiobookshelf/config:/config"
            "${dockerPath}/audiobookshelf/metadata:/metadata"
            "${storagePath}/audiobooks:/audiobooks:ro"
            "${storagePath}/podcasts:/podcasts:ro"
          ];
          ports = [ "127.0.0.1:${toString portCfg.audiobookshelf}:80" ];
          extraOptions = [
            "--network=${dockerNetwork.name}"
            "--memory=512m"
            "--cpus=0.5"
            "--pids-limit=100"
            # OOM-kill candidate (see jellyfin above).
            "--oom-score-adj=500"
            # wget, not curl (QC 2026-12-22): the floating :latest image no
            # longer bundles curl, so the old healthcheck logged
            # "curl: not found" and the container sat permanently unhealthy.
            # Same busybox-wget switch cadvisor already got.
            "--health-cmd=wget -q -O- http://localhost/ping || exit 1"
            "--health-interval=60s"
            "--health-retries=3"
          ];
        };

        # Silo — primary media server (won the A/B trial vs Jellyfin,
        # promoted 2026-12-01). Omnibus image (Silo + bundled PostgreSQL +
        # Redis under one s6 supervisor). The Jellyfin-compat
        # (8096) and Audiobookshelf-compat (13378) ports stay unpublished:
        # they collide with the real services, and Silo's own apps talk to
        # the web port. The image carries its own HEALTHCHECK (20-min
        # start-period absorbs DB migrations) — adding --health-cmd here
        # would silently replace it, so none is set.
        silo = {
          image = images.silo;
          environment = {
            PGID = gid;
            PUID = uid;
            TZ = tz;
            # Image default is off (transcode nodes don't want it); the
            # omnibus server compose pins it on — Watch Party needs Redis.
            ENABLE_REDIS = "true";
          };
          # SECRET_KEY (at-rest credential encryption for the bundled DB)
          # via sops env file, never inlined. Losing it forces an
          # empty-database restart; the key is backed up in the password
          # manager as well.
          environmentFiles = [ config.sops.secrets."silo_secret_key".path ];
          volumes = [
            "${dockerPath}/silo/config:/config"
            # Artwork cache OUTSIDE the writable layer: the unit recreates
            # the container on every image refresh/rebuild, which would
            # wipe a layer-resident cache and re-fetch GBs from TMDB.
            # Stays on the NVMe (small random reads) — the HDD pool is for
            # media, not the artwork cache.
            "${dockerPath}/silo/artwork:/var/lib/silo/artwork"
            "${siloCachePath}/transcode:/tmp/silo-transcode"
            "${siloCachePath}/download-artifacts:/tmp/silo-download-artifacts"
            "${dockerPath}/silo/catalog-seeds:/catalog-seeds:ro"
            "${storagePath}/movies:/mnt/media/movies:ro"
            "${storagePath}/shows:/mnt/media/shows:ro"
            "${storagePath}/kinder:/mnt/media/kinder:ro"
          ];
          # 0.0.0.0 deliberate, same rationale as Jellyfin: Silo's apps
          # switch to http://<LAN-IP>:8090 at home, and Docker's DNAT never
          # traverses the nftables INPUT chain. The HTTPS path is caddy's
          # :8443 listener (caddy.nix) — Silo does not support sub-path
          # proxying, so it cannot join the /<name>/ scheme.
          ports = [ "${toString portCfg.silo}:8080" ];
          extraOptions = [
            "--device=/dev/dri:/dev/dri"
            "--group-add=${renderGid}"
            "--group-add=${videoGid}"
            "--cpus=3.5"
            "--shm-size=2g"
            "--pids-limit=1500"
            # Relative CPU weight + OOM protection for the container's own
            # cgroup (systemd CPUWeight/OOMScoreAdjust on the unit never
            # reached it — live-probe 2026-12-21, before this flag: the scope
            # sat at the default cpu.weight 100). docker run has no v2-native
            # flag; runc ≥ 1.3.2 (docker 29, live-verified 2026-12-22)
            # converts shares via the new quadratic formula
            # w = 10^(L²/612 + 125L/612 − 7/34), L = log2(shares), rounded:
            # 17616 shares → cpu.weight 1001 live (formula predicts 1000.05;
            # runc rounds up) — exactly what CPUWeight=1000
            # meant (the classic 1+(s−2)·9999/262142 mapping gave 1393 here —
            # measured before this correction). The other containers stay
            # unflagged: under this formula 1024 shares maps to exactly the
            # default 100, so flagging them would be a no-op. Deliberately no
            # --memory: Silo bundles PostgreSQL + Redis and its 6G tmpfs
            # scratch is charged to this cgroup — a cap that forgot either
            # would OOM-kill the whole container. No --blkio-weight either:
            # cgroup-v2 io.weight only takes effect under the BFQ scheduler
            # (here: none).
            "--cpu-shares=17616"
            "--oom-score-adj=-500"
            # Graceful-stop window. The oci-containers unit DOES have an
            # ExecStop — the module's `docker stop silo` (QC 2026-12-21,
            # checked in the generated unit) — and docker stop waits only
            # the container's stop timeout, 10 s by default, then SIGKILLs.
            # 110 s mirrors upstream's stop_grace_period (2m) and stays
            # under the module's TimeoutStopSec=120, which must also cover
            # the SIGTERM to the docker run client and the rm in
            # ExecStopPost. On stop Silo fails readiness, finishes
            # in-flight requests, and PostgreSQL shuts down last.
            "--stop-timeout=110"
          ];
        };

        cadvisor = {
          image = images.cadvisor;
          volumes = [
            "/:/rootfs:ro"
            "/var/run:/var/run:ro"
            "/sys:/sys:ro"
            "/var/lib/docker/:/var/lib/docker:ro"
            "/dev/disk/:/dev/disk:ro"
          ];
          ports = [ "127.0.0.1:${toString portCfg.cadvisor}:8080" ];
          extraOptions = [
            "--device=/dev/kmsg"
            "--memory=256m"
            "--cpus=0.25"
            "--pids-limit=75"
            # cpu.weight 50 via the shares→weight map (see silo above), and
            # first OOM-kill candidate.
            "--cpu-shares=418"
            "--oom-score-adj=700"
            # Healthcheck gap closed (audit 2026-11-18): cadvisor is the
            # lynchpin of the TargetDown alert (monitoring.nix) but was
            # the only container without a healthcheck. The image ships
            # busybox wget (live-proven: no curl, no /healthz FILE — the
            # HTTP endpoint is what returns "ok"), so probe that.
            "--health-cmd=wget -q -O- http://localhost:8080/healthz || exit 1"
            "--health-interval=60s"
            "--health-retries=3"
            "--health-timeout=10s"
          ];
        };
      };
    };
  };

  fileSystems."${jellyfinCachePath}" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [
      "size=4G" # fallback budget — Silo now holds the 6G primary share
      "mode=0755"
      "uid=${uid}"
      "gid=${gid}"
      "noatime"
      "nosuid"
      "nodev"
    ];
  };

  fileSystems."${siloCachePath}" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [
      "size=6G" # 4K transcodes need ~2-3GB per session (primary budget)
      "mode=0755"
      "uid=${uid}"
      "gid=${gid}"
      "noatime"
      "nosuid"
      "nodev"
    ];
  };

  systemd.tmpfiles.rules = [
    "d ${jellyfinCachePath} 0755 ${uid} ${gid} - -"
    "d ${jellyfinCachePath}/cache 0755 ${uid} ${gid} - -"
    "d ${jellyfinCachePath}/transcode 0755 ${uid} ${gid} - -"
    "d ${siloCachePath} 0755 ${uid} ${gid} - -"
    "d ${siloCachePath}/transcode 0755 ${uid} ${gid} - -"
    "d ${siloCachePath}/download-artifacts 0755 ${uid} ${gid} - -"
    # Self-healing ownership for the migrated artwork dir: if it's ever
    # lost, recreating it root-owned would leave silo (uid ${uid}) unable
    # to write its cache.
    "d ${dockerPath}/silo/artwork 0755 ${uid} ${gid} - -"
    # Pre-update backup target for docker-image-refresh (all-root chain —
    # see siloBackupPath above). Root-only on purpose: holds Silo database
    # copies. NOT auto-healed with a `d` rule for silo/config below it: a
    # tmpfiles-created EMPTY /config would boot Silo into a silent empty
    # database — a missing dir is a data-loss event and must fail loudly
    # instead.
    "d ${siloBackupPath} 0700 root root - -"
  ];

  systemd = {
    services = {
      "docker-network-jellyfin" = {
        description = "Ensure Docker network '${dockerNetwork.name}' exists";
        after = [
          "docker.service"
          "docker.socket"
        ];
        requires = [ "docker.service" ];
        before = consumers;
        requiredBy = consumers;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectSystem = "strict";
          ProtectHome = "read-only";
        };
        path = [ pkgs.docker ];
        script = ''
          if ! docker network inspect "${dockerNetwork.name}" >/dev/null 2>&1; then
            docker network create "${dockerNetwork.name}" --subnet="${dockerNetwork.subnet}"
          fi
        '';
      };

      # Shared policy for all four container units (containerUnit /
      # storageGate in let). Per-container priorities are docker flags on
      # each container above: systemd weights on these units only ever
      # covered the attached `docker run` client, never the container
      # (dockerd's docker-<id>.scope — live-probe 2026-12-21, and the
      # 2026-12-04 promotion round already flagged this for the weights).
      "docker-silo" = containerUnit // storageGate;
      "docker-jellyfin" = containerUnit // storageGate;
      "docker-audiobookshelf" = containerUnit // storageGate;
      "docker-cadvisor" = containerUnit;

      "docker-image-refresh" = {
        description = "Pull latest Docker images and restart changed containers";
        serviceConfig = {
          Type = "oneshot";
          User = "root";
          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectSystem = "strict";
          ProtectHome = "read-only";
          # The only writable path: silo's pre-update backups. PLURAL is the
          # systemd directive — ReadWritePath (singular) passes eval but
          # systemd silently drops it as an unknown key (no warning logged on
          # this systemd), leaving ProtectHome=read-only in force (hit live
          # 2026-12-22: rsync saw EROFS on the backup).
          ReadWritePaths = [ siloBackupPath ];
        };
        path = [
          pkgs.docker
          pkgs.systemd
          pkgs.coreutils # date, du, df, cut, tail
          pkgs.findutils # retention find
          pkgs.rsync # silo pre-update backup
        ];
        script = ''
          set -eu
          # Running-container compare: restart a container only when the image
          # it RUNS differs from the freshly pulled store image (the weekly
          # pull otherwise bounced every container every Sunday 03:00 even
          # with no new digest). Comparing store-vs-store was a trap: when a
          # restart is skipped mid-transcode, the pull has already updated the
          # store, so every later run saw store==store ("no change") and the
          # container stayed stranded on the old image until upstream pushed
          # ANOTHER digest — the "retried next run" promise could never fire
          # (fixed 2026-11-18). A silo restart is still skipped while ffmpeg
          # is mid-transcode; the next run re-detects running!=store and
          # restarts it. Jellyfin is pinned and absent from this list — it
          # never auto-updates, so there is no restart to guard.
          #
          # Failure isolation (2026-12-21): a `refresh … || rc=1` call keeps
          # going past a failed image and fails the unit only at the end
          # (→ OnFailure ntfy push). set -e is INERT inside a function
          # invoked like that, so every failing command below handles its
          # own error explicitly.
          rc=0

          # Pre-update copy of Silo's /config (the bundled PostgreSQL lives
          # there; :latest can carry a schema migration with no way back).
          # Postgres is stopped first, so the copy is clean; Silo is down
          # for the copy (Sunday 03:00). Availability first: on any failure
          # Silo comes back on the image it was running (the tag is moved
          # back — docker run resolves the tag), the unit fails and the
          # update is retried next run (the next pull moves the tag forward
          # again). docker-prune removes the replaced image within the
          # week, so its registry digest is stored beside the copy for a
          # manual re-pull.
          backup_silo() {
            local container="$1" image="$2" running="$3"
            local stamp dest need have old_ref
            stamp=$(date +%Y%m%d-%H%M%S)
            dest="${siloBackupPath}/pre-$stamp"
            # RepoDigests is an IMAGE field — inspect the image ID, not the
            # container (containers have no such field; QC 2026-12-22: the
            # first live backup recorded "unknown").
            old_ref=$(docker image inspect -f '{{index .RepoDigests 0}}' "$running" 2>/dev/null || echo unknown)

            # Preflight BEFORE anything is stopped: 2x the config size free.
            need=$(du -sb "${dockerPath}/silo/config" | cut -f1)
            have=$(df --output=avail -B1 "${siloBackupPath}" | tail -n 1)
            if ! [ "$need" -gt 0 ] 2>/dev/null || ! [ "$have" -gt 0 ] 2>/dev/null; then
              echo "silo backup FAILED: cannot size (need='$need' have='$have')"
              return 1
            fi
            if [ "$((need * 2))" -gt "$have" ]; then
              echo "silo backup FAILED: need $((need * 2)) bytes free, have $have in ${siloBackupPath}"
              return 1
            fi

            systemctl stop docker-silo.service
            # A failed/timed-out stop can leave the old container alive
            # (SIGKILLed docker run client) — copying then would snapshot a
            # LIVE database. Fail instead of trusting the stop.
            if docker inspect silo >/dev/null 2>&1; then
              echo "silo backup FAILED: container still running after stop - not updating"
              docker tag "$running" "$image" || true
              systemctl start docker-silo.service
              return 1
            fi
            if rsync -a "${dockerPath}/silo/config/" "$dest/"; then
              echo "$old_ref" > "${siloBackupPath}/pre-$stamp.image"
              echo "silo backup written: $dest (replaced image: $old_ref)"
            else
              echo "silo backup copy FAILED - putting $image back on the running image"
              docker tag "$running" "$image" || true
              rm -rf -- "$dest"
              systemctl start docker-silo.service
              return 1
            fi
            # Retention: ~4 weekly copies (dirs + their digest files).
            find "${siloBackupPath}" -mindepth 1 -maxdepth 1 -type d -name 'pre-*' -mtime +27 -exec rm -rf -- {} +
            find "${siloBackupPath}" -mindepth 1 -maxdepth 1 -type f -name 'pre-*.image' -mtime +27 -delete
          }

          refresh() {
            local image="$1" unit="$2" container="$3"
            local running new top
            running=$(docker inspect -f '{{.Image}}' "$container" 2>/dev/null || echo none)
            if ! docker pull "$image"; then
              echo "pull FAILED: $image"
              return 1
            fi
            new=$(docker image inspect -f '{{.Id}}' "$image")
            if [ "$running" = "$new" ]; then
              echo "up to date: $unit"
              return 0
            fi
            if [ "$unit" = "docker-silo.service" ]; then
              # Fail CLOSED: a docker top error (busy daemon) must not look
              # like "no transcode" — treat the silo restart as skippable.
              if ! top=$(docker top silo 2>/dev/null) && [ "$running" != none ]; then
                echo "docker top failed - assuming silo is busy, retried next run: $unit"
                return 0
              fi
              if printf '%s\n' "$top" | grep -q ffmpeg; then
                echo "image changed but silo is transcoding - skipping restart, retried next run: $unit"
                return 0
              fi
              if ! backup_silo "$container" "$image" "$running"; then
                echo "silo NOT updated (backup failed) - retried next run: $unit"
                return 1
              fi
            fi
            systemctl restart "$unit"
            echo "restarted: $unit"
          }
          refresh ${images.audiobookshelf} docker-audiobookshelf.service audiobookshelf || rc=1
          refresh ${images.silo} docker-silo.service silo || rc=1
          refresh ${images.cadvisor} docker-cadvisor.service cadvisor || rc=1
          # Dangling-image cleanup lives in the docker-prune timer
          # (autoPrune --all --force) — no prune here, it was double work.
          exit "$rc"
        '';
      };
    };

    timers."docker-image-refresh" = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "Sun 03:00";
        Persistent = true;
        RandomizedDelaySec = "5min";
      };
    };
  };
}
