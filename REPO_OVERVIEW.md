# REPO OVERVIEW — Quick Reference for AI Models

This is the single-stop reference for understanding this NixOS configuration repository.

**Last updated:** 2026-12-28 | **NixOS version:** 26.11 "Zokor" | **Flake-based:** Yes

---

## What This Repo Is

A personal NixOS flake managing **3 hosts** (yoga, latitude, nix-media) with a modular architecture. Uses Home Manager, SOPS-nix secrets, Disko disk partitioning, and Btrfs impermanence.

---

## Hosts at a Glance

| Host | Hardware | Role | Special Features |
|------|----------|------|------------------|
| **yoga** | Lenovo Yoga 7 Slim Gen 8 (AMD Ryzen) | Primary laptop | Impermanence (root wiped), SecureBoot, LUKS, Btrfs, dual desktop (niri+Noctalia / GNOME attrs), virt-manager (Windows VM) |
| **latitude** | Dell E7450 (Intel) | Legacy laptop | Lix package mode, nvidia-disable, TLP power, Disko (LUKS + ext4), opencode |
| **nix-media** | Intel N100 Mini PC | Media server | Docker (Silo primary, Jellyfin pinned fallback, Audiobookshelf), Prometheus+Grafana, Caddy, NFS, systemd-networkd |

---

## Directory Structure — What Goes Where

```
├── flake.nix                  # ENTRY POINT: inputs, outputs, host definitions
├── flake.lock                 # Pinned input revisions
├── lib/
│   ├── mkHost.nix             # Host builder function — how all hosts are constructed
│   └── keys.nix               # Fleet SSH public keys → fleetKeys specialArg (authorizedKeys single source)
├── modules/
│   ├── core/                  # Always-on: boot, nix, users, networking, locale, sysctl
│   ├── features/              # Optional: desktop, bluetooth, fonts, impermanence, VPN, VMs, etc.
│   └── hardware/              # GPU drivers, KVM, TDP, nvidia-disable
├── profiles/                  # Role bundles applied via mkHost (laptop, desktop-gnome, desktop-niri)
├── hosts/
│   ├── yoga/                  # Host-specific: default.nix, disks.nix (disko), home.nix, opencode.nix (enable + persistence), yoga-s2h.nix (suspend-then-hibernate hook; body in yoga-s2h.sh), wifi-heal.nix (post-resume wifi radio heal), touchpad.nix (ELAN06FA episode capture+rebind tool `yoga-touchpad-reset` — OFF by default, one-line activation via features.touchpad-reset.enable)
│   ├── latitude/              # Host-specific: default.nix, disks.nix (disko), hardware-configuration.nix (drivers only), home.nix
│   └── nix-media/             # Host-specific: default.nix, media.nix (NFS export + `host.media.ports`), docker.nix, monitoring.nix, caddy.nix, maintenance.nix (auto-upgrade + weekly reboot, Result-probe guard), ntfy.nix + alertmanager-ntfy-bridge.py (push alerts, daily heartbeat; `ntfy_topic_user` renders the same key user-readable so interactive pushes work), zsh-functions.zsh (aria + unrarall media helpers, read into `programs.zsh.interactiveShellInit`, `@mediaLane@` substituted in default.nix: `aria` = links.txt inbox → lane, detached, session file for resume/retry, ntfy on finish, link archives pruned after an error-free run; `unrarall` = extract in cwd, per-set `.aria2` in-flight guard, verify-before-delete via `unrar vt` name+size, `-d` auto-delete verified sets, `-b` detached), dashboards/, landing.html, hardware-configuration.nix
├── home/                      # Shared Home Manager: battery refresh, browsers, cnl2.nix (Click'n'Load listener) + cnl2.py, terminal, theme, git, opencode + opencode-skills/ (portable docx/pdf/pptx/xlsx skills), niri.nix (compositor KDL) + noctalia.nix (shell) + assets/fonts/ (vendored Google Sans Flex)
├── pkgs/                      # Custom packages: fluent-icons, zcode (AppImage), mikromcp, is-on-ac
├── secrets/                   # SOPS-encrypted per-host secrets (age keys)
├── tests/                     # 7 NixOS VM tests, run via `scripts/test-suite vm` (NOT part of `checks`)
├── README.md                  # Fleet overview + operating commands (human entry point)
├── REPO_OVERVIEW.md           # This file
├── SOPS_RUNBOOK.md            # Secrets architecture, re-encryption/rotation procedures, troubleshooting
├── AGENTS.md                  # Rules for AI coding agents (conventions, QC workflow)
├── scripts/                   # install.sh (installer), update-safe (safe updater), test-suite (shared agent QC), power-probe, export-zcode-memory (mirrors to local-only ~/nixos-knowledge)
└── .github/workflows/         # CI: weekly flake updates + lint checks
```

---

## Module Architecture

### Core Modules (`modules/core/`) — Always included

| File | Purpose |
|------|---------|
| `audio.nix` | PipeWire audio, ALSA, PulseAudio; `services.pipewire.enable` defaults to "a desktop feature is on", so headless nix-media carries no audio stack and no override; clock quantum cap |
| `boot.nix` | systemd-boot, Plymouth, `/tmp` tmpfs (no scheduler udev rule since 2026-10-24 — kernel defaults are `none`/NVMe and `mq-deadline`/SATA; the old rule forced `none` onto the SATA SSD) |
| `input.nix` | libinput input handling |
| `locale.nix` | Timezone, locale, German XKB layout (fleet-wide — console VTs + LUKS prompt derive their keymap from it via `useXkbConfig`; previously GNOME-only, which left yoga/nix-media consoles on `us`) |
| `networking.nix` | Base networking (NetworkManager, iwd, systemd-resolved) |
| `openssh.nix` | sshd with fleet-hardened defaults (PasswordAuthentication=no, KbdInteractiveAuthentication=no — key-only, never passwords, 2026-10-16 —, PermitRootLogin=no; UseDns not set since 2026-12-10 — `no` is sshd's built-in default); `openFirewall` is derived from `mgmtLanCidr` (null → open on all interfaces, CIDR → firewall closed + nftables accept rule from the management LAN, with an assertion that nftables is enabled); `profiles/laptop.nix` sets the CIDR for the laptops, nix-media opts out with `openFirewall = true` |
| `nix.nix` | Flakes, caches (nixpkgs cache, cachix), GC, store optimization; `core.nix.trustedUsers` (default root + mainUser; nix-media narrows to root-only — dk's docker membership is already root-equivalent #2 there, 2026-11-15) |
| `shell.nix` | zoxide shell integration |
| `sysctl.nix` | Kernel parameters |
| `systemd.nix` | systemd manager timeouts, coredump disabled, fleet journald cap (`SystemMaxUse=200M` mkDefault — latitude overrides 100M, nix-media carries its own persistent block) |
| `users.nix` | Main user account, group membership; `core.users.authorizedKeys` writes declarative SSH pubkeys to `/etc/ssh/authorized_keys.d/$USER` (additive to `~/.ssh/authorized_keys`; set on nix-media + latitude since 2026-10-19, referencing `fleetKeys.users.dk` from `lib/keys.nix` since 2026-11-15 (trust-domain structure: hosts authorize the whole per-user list, so key rotation only touches `lib/keys.nix`)) |

### Feature Modules (`modules/features/`) — Toggle on/off per host

| File | Purpose |
|------|---------|
| `desktop-gnome.nix` | GNOME 50, GDM, dconf, XDG portals |
| `desktop-niri.nix` | niri desktop (`features.desktop-niri.enable`; attr `yoga` + `profiles/desktop-niri.nix`): `programs.niri` (nixpkgs module — session entry `niri`, gnome-keyring, portals via xdg-desktop-portal-gnome; niri 26.04's native systemd session needs NO uwsm: `niri-session` → `niri.service` `BindsTo=graphical-session.target`), noctalia-greeter (`services.displayManager.noctalia-greeter` from the `noctalia-greeter` flake input's NixOS module, imported ONCE here — importing the same flake-module attrset from two repo modules does NOT dedupe, fresh module identity per evaluation, option declarations collide; greetd-backed with its own bundled wlroots compositor, `session.default = "Niri"`, de/nodeadkeys keymap, Posy cursor, `passwordless-sync-users` polkit rule so the shell syncs wallpaper/palette to the greeter without a prompt), optional greetd autologin (`greeter.autoLogin`; yoga sets it in `hosts/yoga/default.nix` — the profile stays neutral like the GNOME one — `services.greetd.settings.initial_session` wired directly because the upstream greeter module does not translate `services.displayManager.autoLogin`; fires only at boot, after logout greetd falls back to the greeter; the HM `noctalia-lock-at-boot` oneshot locks the fresh session so auth moves to the Noctalia lock screen — `After=graphical-session.target` is load-bearing, see Known Gotchas), PAM greetd/login keyring (the Noctalia lock screen hardcodes PAM `login`), gvfs + GTK apps + `xwayland-satellite` (niri ≥25.08 spawns it from PATH on demand — without the package X11 clients fail to open), upower. No polkit agent or cliphist package: Noctalia ships both functions. HM side: `home/niri.nix` + `home/noctalia.nix` (the shell is a home-manager user service, no NixOS shell module); battery-refresh runs its niri backend (`niri msg`, selected off `desktop.niri.enable`) — the output blocks in `home/niri.nix` carry resolution-only modes (one per `desktop.monitors` entry: niri picks the highest rate for it; an omitted mode would take the EDID-preferred 60 Hz on the panel). Mutually exclusive with `desktop-gnome` (assertions in both feature modules) |
| `bluetooth.nix` | BlueZ stack |
| `brave.nix` | Managed Brave policies → `/etc/brave/policies/managed/origin.json` (`features.brave.enable`, on yoga+latitude): Origin mode flip (`BraveOriginFeatureEnabled`, free on Linux) + debloat list; supersedes the former hand-maintained `bloat.json` at the same path (its impermanence entry was removed 2026-10-04) |
| `fonts.nix` | Font packages, fontconfig |
| `impermanence.nix` | Btrfs root wipe on boot, persist to `/persist`; plus a `persist-heal` activation hook (prepended to impermanence's `persist-files` snippet) that auto-migrates/backs up stray plain files at bind targets before every activation — atomic-rename writers (GTK `recently-used.xbel`, mutter `monitors.xml`) otherwise replace the boot symlink and fail every subsequent switch with "A file already exists" (impermanence #147; xbel removed from `hosts/yoga/home.nix` 2026-11-25 for that reason) |
| `litellm.nix` | LiteLLM OpenAI-compatible gateway (loopback by default, `listenAddress` to expose; ON on nix-media at 0.0.0.0 behind trusted tailscale0 — config via sops `litellm_config` side file, see module header) |
| `mnamer.nix` | Media organization tooling (feature options + two tools; consumed by nix-media). Two generated mnamer configs from one generator — one safe config per lane (`no_guess=true` asserted, `extraSettings` merged inside `json.generate`, the main config ignores `.*/kinder/.*`). The Python lives in the flake-overlay attribute `pkgs.mnamer-python-lib` under importable names: `mnamer-tools.py` — **Tool 1 `mnamer-tools`** (verbs `overview` / `kinder-overview`, `--no-prompt`, `--ascii`): parses mnamer's own `--test` output into a boxed overview (CONFIRMED rows numbered / COLLISION / SKIPPED / needs-a-pick), confirm prompt `y / s / N / <rows>` (`c` is still accepted as an alias; `2,3` or `2-5` = only those, `-2,3` = all but those; left-out rows go to the picker), imports the selected rows in one explicit-source run and verifies each on disk (source gone + destination size), then one card per leftover series with up to 3 TVMaze suggestions (spaced name searched first, raw name as fallback; a used pick is remembered as id + name and offered on Enter) or a typed id, delegated to the doer; `media-doer.py` — **Tool 2 `doer <tvmaze-id> [folder]`** (python3-only closure, independent of mnamer): files with an explicit `SxxExx`/`1x02` name are placed directly from the filename, bare-number files go through a per-season confirmation — `y` takes the default chunk, `<count>` / `<count>:<start>` take that many and re-ask the same season, `k` keeps each file's own number, `n` moves on, `s<n>` jumps to a season, otherwise numbered by position; files go folder by folder and the default chunk ends where the numbers restart; `r` at the plan prompt redoes the season answers — then preview, collision pre-check, same-stem sidecars follow; `media-provider.py` (TVMaze only, TVDb slot reserved); `mnamer-ui.py` (boxed renderer). Crash rescan is defensive (mnamer 2.6.0 crashed on some names; 2.7.2 guards the language parse). Battery `tests/mnamer-tools/` runs as flake check `mnamer-tools`. mnamer from stock nixpkgs (2.7.2 on the 26.11 pin; the former local `pkgs/mnamer.nix` pin was dropped 2026-12-10 once 26.11 stocked 2.7.2 — future nixpkgs bumps may carry it to 2.8, accepted). Exit codes 0 · 3 declined · 1 failure · 130 |
| `secureboot.nix` | Lanzaboote Secure Boot |
| `sops.nix` | SOPS-nix secret decryption |
| `spotify.nix` | Spotify desktop client patched with SpotX (ad blocking) at build time (`features.spotify.enable`, laptops via `profiles/laptop.nix`): consumes the overlay-only `spotx-nix` flake input (no NixOS/HM module upstream) inside `mkIf` — disabled hosts never evaluate `spotify-spotx`; `spotxArgs` option passes extra SpotX-Bash flags; `nativeWayland` (default true) wraps `bin/spotify` to set `NIXOS_OZONE_WL=1` scoped to the app — the client is CEF/Chromium and otherwise sits under XWayland at 1x (tiny UI, oversized cursor on scale-2 outputs; QT_* vars are no-ops, and a hardcoded scale factor would double-scale under GNOME) — the nixpkgs wrapper's hook then unsets `DISPLAY` so it runs native Wayland with the compositor's scale; state persisted on yoga as `~/.config/spotify` |
| `virtualization.nix` | QEMU/KVM, libvirt, virt-manager, SPICE USB redirection, per-guest launchers/DHCP reservations (`features.virtualization.guests`), optional virtio-win ISO at `/var/lib/libvirt/images/virtio-win-nix.iso` (`features.virtualization.virtioWinIso`, off by default since 2026-10-24 — it pinned ~700 MB into every generation and is only needed during a Windows install), self-healing default-network unit, libvirt firewall backend pinned to iptables + scoped virbr0 DHCP/DNS input rules (see Known Gotchas) |
| `vpn.nix` | Tailscale mesh VPN |
| `power-tlp.nix` | TLP power management; `pd.enable` option (`mkEnableOption`, default off) wires `services.tlp.pd` — the tlp-pd D-Bus profile switcher (performance/balanced/power-saver via the standard power-profiles API; on for yoga since 2026-11-25). Module default governors are `powersave` (schedutil is invalid under pstate active mode) |
| `kernel.nix` | Kernel variant (zen) |
| `oomd.nix` | systemd-oomd |
| `zram.nix` | ZRAM swap; `algorithm` option (fleet default lz4 — keeps the NVMe asleep; zstd = better ratio, more CPU per page, A/B first) and `vm.watermark_scale_factor=125` since 2026-11-25 (earlier background reclaim, standard zram tuning; expected effect small — yoga's measured memory-stall load was ~0.3 % of CPU time). **Latitude only since 2026-12-14** — yoga moved to `zswap.nix`; the four vm.* sysctls are mirrored there so they don't vanish per-host |
| `zswap.nix` | zswap compressed swap cache in front of the disk swapfile (yoga only since 2026-12-14): kernel params `zswap.enabled=1`/`compressor`/`max_pool_percent`, the four vm.* sysctls moved here from zram.nix, and an assertion against coexisting with zram (zswap fronts every swap device — double compression). Shrinker stays off (kernel default N — NVMe sleep); no zpool parameter exists any more (zsmalloc only, verified live on 7.3.8-zen1) |
| `swapfile.nix` | Disk swap (shared laptop pattern since 2026-11-15: yoga 16G, latitude module-default 8G at `/var/lib/swap/swapfile`) — overflow tier below zram on latitude; on yoga (zswap) it is the only swap device and zswap's backing store |
| `nas.nix` | NFSv4 mount via Tailscale (automount, gated on tailscale-online) |
| `onlyoffice.nix` | OnlyOffice integration — the app's .desktop wrap injects `XCURSOR_SIZE=cursorSize` (64 on yoga) per app and strips the `text/*` MimeType claims (2026-11-28: OnlyOffice hijacked text/plain + subtypes via gio fallback; text-like files pin to GNOME Text Editor via `hosts/yoga/home.nix` mimeApps, office family stays); never exported globally since 2026-10-18, because uwsm's env preloader sources /etc/profile last and a global export beat theme.nix's HM-level 32 at boot (the oversized cursor on the reboot lock screen) |
| `filesystem.nix` | Btrfs scrub/balance, ext4 tuning |
| `network-optimization.nix` | BBR, buffer tuning |

### Hardware Modules (`modules/hardware/`) — Device-specific

| File | Purpose |
|------|---------|
| `default.nix` | `hardware.isPhysical` gate: fwupd + redistributable firmware + per-vendor `updateMicrocode` (mkDefault true, both vendors — upstream default is plain `false`; moved from the host files 2026-10-17, wrong-vendor ucode blob is inert) |
| `amd-gpu.nix` | AMD GPU + VA-API |
| `intel-gpu.nix` | Intel GPU (VPL, OpenCL, GuC) — used by nix-media |
| `amd-kvm.nix` | AMD KVM module |
| `nvidia-disable.nix` | Disable discrete NVIDIA (latitude — this unit's E7450 has the optional dGPU, deliberate) |
| `ryzen-tdp.nix` | AMD Ryzen TDP limits (AC/battery profiles via the shared `pkgs/is-on-ac` probe); owns the `ryzen_smu` module (moved from hosts/yoga 2026-12-10; the kernel-7.2 build pin was dropped 2026-12-10 — nixpkgs stock carries the d298366 cpuid fix and evaluated to the identical drvPath). Trigger lore: `SYSTEMD_WANTS` only fires on device activation (systemd.device(5)), so power-supply `change` uevents are handled with a udev `RUN+` restart and `powerManagement.resumeCommands` for resume — `post-resume.target` was removed in NixOS 26.05 |

### Profiles (`profiles/`) — Pre-built role bundles

| File | Includes |
|------|----------|
| `laptop.nix` | bluetooth, TLP, zram (latitude; yoga overrides it off in favour of zswap), swapfile (disk overflow tier, `mkDefault`; size per host), network-optimization, zen kernel, oomd, SecureBoot, Tailscale, `pkgs.libva-utils` (lifted from both host files 2026-10-19). Fleet laptop baseline moved here from the host files 2026-10-17: `core.users.description`, `core.openssh` (mgmt-LAN SSH), `features.nas`/`features.brave`/`features.spotify` enables, nftables firewall hardening comment + `openssh.openFirewall = false`. system76-scheduler was removed here 2026-11-25 (foreground boost has no niri/GNOME-shell integration in this fleet — execsnoop watcher + renice-on-every-exec with no benefit; see the comment in the file) |
| `desktop-gnome.nix` | GNOME desktop, fonts |
| `desktop-niri.nix` | niri + Noctalia desktop, fonts |

---

## How Hosts Are Built

`lib/mkHost.nix` is the host builder. Every host is defined in `flake.nix` like (all `mkHost` options shown; `profiles`, `withHardware` and `lix` have defaults — e.g. yoga omits `lix`, which defaults to `true`):

```nix
nixosConfigurations.yoga = mkHost {
  hostname = "yoga";
  mainUser = "dk";
  profiles = [ "laptop" "desktop-niri" ];  # yoga-gnome attr = same host with "desktop-gnome"
  withHardware = true;
  lix = true;  # true → Lix from nixpkgs (cached), false → CppNix
  hmModules = [ ... ];
  extraModules = [ ... ];
};
```

**Desktop switching (yoga):** `yoga` (niri + Noctalia + noctalia-greeter — the daily driver, promoted from the former `yoga-niri` attr 2026-11-14) and `yoga-gnome` (GNOME + GDM, the backup DE) are the same machine with different desktop profiles — `features.desktop-niri` and `features.desktop-gnome` assert against each other. Switch desktops by rebuilding the other attr (`nus yoga-gnome switch` / `nus yoga switch`); no config edits. The retired Hyprland + Lucid + DankGreeter stack lives on the `archive/hyprland-lucid` branch (DMS testbed: `dux-shell` branch).

`mkHost` applies:
1. Core modules (always)
2. Feature modules (always, but toggled via `mkIf`)
3. Hardware modules (if `withHardware = true`)
4. Profile modules
5. Infrastructure: sops-nix, home-manager, disko
6. nixpkgs config with overlays (fluent, zcode, mikromcp, is-on-ac — single overlay stage; an old second overlay that disabled `python313Packages.fastmcp`'s test suite is GONE, as is the quickshell/dms-greeter stage that died with the Hyprland stack 2026-11-14)
7. Traceability: `system.configurationRevision = self.rev or self.dirtyRev or null` (added 2026-10-19 — `nixos-version --configuration-revision` then answers which commit a running system was built from). nix-media's auto-upgrade references its clone as `git+file:` (since 2026-12-28): a `path:` ref carries no revision, so this stayed `null` on every auto-upgraded generation there
8. specialArgs (NixOS + HM): `inputs`, `flakeRoot`, `mainUser`, `homeDirectory`, `fleetKeys` (`lib/keys.nix` — SSH public-key constants)

---

## Home Manager (`home/`)

Shared across all hosts via `home/default.nix`:

| File | Purpose |
|------|---------|
| `default.nix` | Entry point, session vars (`EDITOR=ox`), GNOME-shell extension dconf pins (gated off on the niri session since 2026-10-17) |
| `battery-refresh.nix` | Panel refresh-rate switch on battery (`desktop.battery-refresh.*`) — a `systemd.user.services.battery-refresh` bound to `graphical-session.target` in every session (niri: `niri msg output … mode`, picked first by an explicit niri > GNOME selector; GNOME: `gnome-monitor-config`); also home of the shared `desktop.monitors` option (formerly `desktop.hyprland.monitors` — the session-independent monitor definition list hosts/yoga/home.nix sets once for every attr, read by `home/niri.nix` for one output block per entry (head = panel, later entries = external outputs; positions are emitted since 2026-11-19) and by this daemon for its AC/battery modes (panel = head entry); the assertion enforcing an explicit WxH@Hz entry lives right next to it); AC/battery detection via the shared `pkgs/is-on-ac` probe; since 2026-10-24 the daemon also probes the panel's actual Hz each poll (`niri msg -j outputs` — `current_mode` index, `refresh_rate` in millihertz / `gnome-monitor-config list`) and re-applies on mismatch — hibernate resume used to leave the panel stuck at 120 Hz on battery. niri spells its apply modes per compositor grammar (matches EDID strings exactly, three decimals); the GNOME backend passes the target Hz and resolves it to the panel's exact EDID mode ID by grepping `gnome-monitor-config list` at apply time (2026-12-10 — gmc matches `--mode` strings exactly too, a plain `@60` never matches) — the shared loop takes them as `acMode`/`batMode` parameters since 2026-11-07 (GNOME: target-Hz integers since 2026-12-10, plus an assertion forcing an explicit panel `scale` since `-s` is passed verbatim) |
| `browsers.nix` | Firefox + Brave with managed extensions (Firefox: uBlock Origin + Bitwarden; Brave: none since 2026-12-05 — the CNL Decryptor extension was dropped for the local cnl2 listener), policies. Firefox is the pinned default browser via `xdg.mimeApps` (store-symlinked `mimeapps.list` — runtime write attempts by Brave fail; changing the default = flake edit; yoga's zcode deep-link handler is folded in via `hosts/yoga/home.nix`). Brave launches with `--password-store=basic` (deliberate: keyring not reliably unlocked before the browser under autologin) and `--no-default-browser-check`; system-side policies in `modules/features/brave.nix` |
| `cnl2.nix` + `cnl2.py` | Local Click'n'Load 2 decryptor (`custom.cnl2.*`, enabled on yoga): a socket-activated `systemd.user` pair (`cnl2.socket` owns `127.0.0.1`/`[::1]` :9666 for the graphical session, `cnl2.service` materializes on the first request and exits after 5 min idle — zero idle RAM, no resident python) impersonating the JDownloader endpoint so hoster CNL buttons work with NO download manager and NO browser extension (replaced Brave's "CNL Decryptor" 2026-12-05). The script is stdlib python + the openssl binary (no `python3Packages.cryptography` in the closure; built via `writers.writePython3Bin`, also on PATH as `cnl2-decrypt` for `--html < form.html` one-shots). AES-128/256-CBC (IV = key's first 16 bytes; 32/64-hex `jk`), zero- and PKCS#7 padding, literal-hex `jk` regex only (obfuscated `jk` → 400, never eval — pyLoad RCE lesson); every 400/403/413 is WARN-logged (form failures with source + the page-sent jk) so a dead click is diagnosable in the journal; serves `/jdcheck.js`, `/flash/add(+crypted2)`, `/last(.json)`; CORS: the fetch/XHR preflight (OPTIONS) is answered — the hide.cx handshake 501'd it until 2026-12-08, so real CNL POSTs never arrived — but `Access-Control-Allow-Origin` is echoed ONLY on `/flash/add*` responses (bodies: the JD-exact `success` line / the failure line, nothing sensitive — non-URL decrypt output 400s instead of reaching the clipboard, per the 2026-12-09 Brave review); `/last(.json)`, `/` and `/decrypt` stay CORS-dark so websites can never read captures; Host-header allowlist (DNS-rebinding), 413 body cap, 501 for CNL1 DLC containers; links land in the clipboard (`KillMode=process` keeps the forked wl-copy alive across idle exits), the journal and `$XDG_RUNTIME_DIR/cnl2/last.txt` (`RuntimeDirectoryPreserve`); URL extraction allowlists link schemes (http/https/ftp/ftps + magnet only — `file:`/`smb:`/custom handlers never reach the clipboard, 2026-12-19), `jk` hex keys must be boundary-delimited 32/64-hex runs (a 33/65-hex run fails loudly instead of silently decrypting with a truncated key, 2026-12-19), unpadded base64 is pad-restored before decode, passwords in debug logs stay `<hidden>` unless `CNL2_LOG_PASSWORD=1` (opt-in env, not an option), under systemd every log line carries a journald priority prefix (`SyslogLevelPrefix` — `journalctl -p warning` filters), and the user unit is hardened (`SystemCallFilter @system-service`, kernel/namespace/clock/hostname locks, `RestrictSUIDSGID`/`RestrictRealtime`, `UMask 0077` — `systemd-analyze --user security` scored 8.5 EXPOSED before, 2026-12-19); logging is quiet by default (ONE INFO line per capture + WARN with reason on every failure path — a dead click is still diagnosable); `custom.cnl2.logLevel = "debug"` restores the full trace (every request line with status + Referer/Origin, preflights, per-URL/password lines) — that trace is what identified the two real click-blockers (Brave's ≥146 per-site "Apps on device" loopback permission — the "Local network" prompt is a different, insufficient grant — and the CORS preflight 501, both verified live 2026-12-08). Battery: `tests/cnl2-tools` (flake check `cnl2-tools`) |
| `terminal.nix` | Terminals split per stack (2026-11-08: the foot trial won, kitty LEFT the niri attr): **foot is the terminal of the niri/Noctalia attr** (`programs.foot`, gated on `desktop.niri.enable` + `programs.terminal.foot.enable` — `foot.ini` via HM settings, foot-server unit for instant `footclient` windows; Rosé Pine main palette from the shared `rosePine` attrset (the same hexes feed fzf + btop — one source, no drift), font from the shared `programs.terminal.fontSize`/`fontFamily` options (foot appends the Mono cut → CaskaydiaCove Nerd Font Mono 11; kitty-only options until 2026-12-19), `dpi-aware=no` (logical-pt sizing at scale 2), foot draws opaque and is frosted compositor-side by the niri window rule — foot 1.27 keys: `[colors-dark]` palette + `alpha`, `cursor = <text> <block>`, strict RRGGBB — validate with `foot --check-config`, never from memory); **kitty stays the terminal of the GNOME hosts** (`programs.kitty` gated on `!desktop.niri.enable`: static dark palette — kitty never follows light/dark (2026-09-30); Nord via `themeFile`, `background_opacity` 0.93 — mutter has no blur (the dormant Rosé Pine/noctalia branches were removed 2026-11-08, the lucid Glass include died with the stack 2026-11-14); `--single-instance` symlinkJoin wrap — first launch pays full startup cost, later launches attach to the running instance; the dormant ghostty options were removed 2026-11-14 — kitty won the slot 2026-09-27 and ghostty was never re-flipped), Fish shell (hydro, fzf-fish) + the `nus` wrapper (`programs.fish.functions.nus` — moved here from hosts/yoga/home.nix 2026-10-19 so both laptops have it), fzf colors per palette via the `fzfColors` role map + a Nix-built `--color=` option string (Rosé Pine on the niri attr — the same `desktop.niri.enable` flag drives foot + fzf + btop since 2026-12-19, was noctalia: iris accents, gold marker, rose hl+; Nord single-accent elsewhere), btop (nord theme elsewhere — ships with btop; on the niri attr the vendored upstream `rose-pine/btop` theme ships via HM's `programs.btop.themes` (`~/.config/btop/themes/rose-pine.theme`) with `color_theme = "rose-pine"` — btop 1.4.8 ships no rose-pine theme AND `color_theme` does NOT accept absolute store paths (it matches filenames inside its theme dirs only — the former full-path setting silently loaded the Default theme, live-straced 2026-12-19)), bat stays Nord (bat 0.26.1 ships no Rose Pine theme), fastfetch.minimal, CLI tools (`grc`/`nvd`/`nix-output-monitor` dropped 2026-12-19 — grc's fish plugin was never wired; nh 4.5.2 ships its own diffing (dix) + build monitor (rom)) |
| `theme.nix` | Colloid GTK (Nord), Fluent icons, Posy cursors, `switch-theme` script (runtime owns `~/.config/gtk-4.0` via the colloid symlink farm — the former lucid/DMS skip branch died with the stack 2026-11-14), darkman (off on the noctalia attr — day/night is Noctalia's `theme.mode = "auto"` job; since 2026-11-18 apps follow via Noctalia's gtk3/gtk4 templates: `noctalia.css` regenerated from the wallpaper-M3 palette at every flip, gsettings `adw-gtk3`↔`adw-gtk3-dark` swap; the settings.ini pin is the `adw-gtk3` fallback) |
| `niri.nix` | niri session config (`desktop.niri.enable`): hand-written KDL deployed to `~/.config/niri/config.kdl` through a build-time `niri validate -c` runCommand gate (broken config fails the rebuild, not first login). Binds mirror the Hyprland muscle memory (SUPER+T/Q/R/P/L/TAB/N/M/comma, workspaces SUPER+N focus + SUPER+SHIFT+N move, monitors SUPER+SHIFT+<arrow> focus + SUPER+SHIFT+CTRL+<arrow> move the focused column across, XF86 keys with the 10% brightness steps); shell surfaces go through Noctalia IPC (`noctalia msg panel-toggle launcher|session|clipboard|control-center notifications`, `session lock`, `settings-toggle`; ALT+TAB = `window-switcher hold`, ALT+SPACE = native `switch-layout` de↔us since 2026-12-10 — replaces the xkb `grp:alt_shift_toggle`, which fired on ANY Alt+Shift chord and flipped the layout as an Alt+Shift+Tab side effect). Fully static — no shell-written include fragments (the DMS-era `dms/*.kdl` includes are gone). Noctalia glue per the upstream niri recipe: `debug { honor-xdg-activation-with-invalid-serial }` (notification actions/window activation), float rule for the settings window (`dev.noctalia.Noctalia`, 1080x920), `layer-rule` placing `^noctalia-backdrop` within the overview backdrop (blurred overview, pairs with `backdrop.enabled` in `home/noctalia.nix`), compositor blur on the shell surfaces + the window switcher (`background-effect { blur true; xray false }`, backed by the global `blur` node mirroring the Hyprland frost: passes 2, offset 5, noise 0.04, saturation 1.0). No `Mod+Shift+Slash` bind: on the de layout niri also fires it as Mod+Shift+7. No clipboard-watcher autostart (Noctalia keeps its own history). One output block per `desktop.monitors` entry (home/battery-refresh.nix): the panel (head) gets the resolution-only mode + `variable-refresh-rate on-demand=false` (always-on VRR, adapts within the mode battery-refresh selects; the daemon's probe reads the nominal current_mode rate, so the two compose), external entries get mode/scale/position and NO VRR (session-scoped toggle: `niri msg output <monitor> vrr on` — the 4K M27 above the panel, centered at scale 1.5; since 2026-12-25 the external is matched by make/model/serial, not connector name, so USB-C port swaps (DP-2 → DP-1 renames) no longer detach the block; positions are LOGICAL pixels, a scale divides the resolution: panel scale 2 → 1536x960 logical); active-only focus ring (Rosé Pine iris `#c4a7e7` on the focused window, inactive transparent — hand-picked accent, NOT the shell palette: that follows the wallpaper M3 since 2026-11-15, home/noctalia.nix), 12px gaps, 16px corner radius, Hyprland float rules (FileRoller/Loupe/Bitwarden/Firefox PiP) as app-id window rules. Window-open policy: a global `open-maximized true` rule opens every window as a maximized COLUMN (full working area minus struts and gaps — never edge-to-edge) with `open-maximized-to-edges false` kept alongside (a granted client xdg-maximize request = niri's maximize-to-edges state, genuinely edge-to-edge bar-only, which is what Firefox/ZCode restore from their profiles); foot/footclient are the exception (`open-maximized false` → the layout default-column-width 0.5, half width; APP-ID TRAP: Mod+T footclient windows report app-id `footclient`, direct `foot` runs `foot` — match both or they silently miss the rule), SUPER+SHIFT+F = `maximize-column` toggle (SUPER+F stays fullscreen — niri's defaults have the pair swapped). Mod+Ctrl+F = `maximize-window-to-edges` toggle (niri's default Mod+M is btop here); zcode (Electron) self-maximizes AFTER mapping and niri grants post-map maximize requests unconditionally (`src/handlers/xdg_shell.rs` — the map-time deny rule can't catch it), so the desktop entry routes through the `zcode-unmax` wrapper (home/niri.nix) which waits for the new window to reach the to-edges state and trades it for a maximized column — proven live 2026-11-07. Terminal frost IS rule-forced: kitty (trial era) spoke ext-background-effect itself but client-requested blur rendered focus-asymmetric (pixel-proven: the xray backdrop sampling is focus-keyed in niri 26.04, upstream-quirk, terminal-agnostic), so foot — the terminal of this attr since 2026-11-08, kitty removed — draws fully opaque and the rule sets `opacity 0.75` + `background-effect { blur true; xray true }` on `^(foot|footclient)$` (rule-forced `xray false` rendered the FOCUSED window fully opaque — never force blur without xray). Motion: Lucid-parity window open/close (220ms/150ms ease-out) + softened niri springs (damping-ratio 0.9, stiffness 400) on workspace-switch/window-movement/horizontal-view-movement, eased resize and `overview-open-close` (150–250ms), `overview { zoom 0.9 }` for bigger tiles in the blurred overview; option `desktop.niri.touchpadResetCommand` (nullOr str, default null) — set only by `features.touchpad-reset` in `hosts/yoga/touchpad.nix`, renders the Mod+Shift+T touchpad capture+rebind bind; OFF emits NOTHING (not even comments) so the built config stays byte-identical to pre-option configs |
| `noctalia.nix` | Noctalia shell v5 (`desktop.noctalia.enable`, pushed on by `features.desktop-niri`): imports the `noctalia` flake input's `homeModules.default` (`programs.noctalia` — package from the input's own cachix-backed build, `noctalia.service` on `graphical-session.target`, declarative `~/.config/noctalia/config.toml` as a store symlink behind the build-time `noctalia config validate` gate — never disable `checkConfig`). Layered config: GUI edits land in `~/.local/state/noctalia/settings.toml` and WIN over the Nix baseline (persisted; harvest with `noctalia config export merged`). Layer-of-record harvests: 2026-11-08 (full state strip, backup `settings.toml.bak-2026-11-08`) and 2026-11-15 (second drift harvested into nix, commit `7ffd2ac`; its state strip lands only AFTER the switch that deploys it — deleting `settings.toml` while the shell runs makes it file-watch reload the CURRENT generation's baseline, live-observed 2026-11-15). Theme (2026-11-15 wallpaper harvest; auto mode RESTORED 2026-11-17): palette follows the WALLPAPER — `source = "wallpaper"` + M3 `wallpaper_scheme = "m3-content"` (Material-3 tonal extraction from the current wallpaper, re-themes on wallpaper change), `mode = "auto"` flips dark/light on the `[location]` sunrise/sunset schedule — `shell_mode = "follow"` + `sync_color_scheme = true` (v5.5.0 defaults, spelled out) make the shell AND apps follow: browsers/Electron/Qt read the freedesktop color-scheme Noctalia writes (GTK is covered by the templates below); fixed `dark` between 2026-11-15 and 2026-11-17 (the harvest baked in the GUI's parked state — GUI/IPC mode toggles write `theme.mode` into the state layer and override nix, remove that key from `settings.toml` to get back to auto), fallbacks community palette `Tomorrow` / builtin `Nord`; `theme.templates.enable_builtin_templates = true` since 2026-11-18 (supersedes the 2026-11-08 GUI choice of off, which stranded GTK4 apps dark behind an orphaned Colloid gtk.css), ids `gtk3`+`gtk4` — every mode flip regenerates `~/.config/gtk-{3,4}.0/noctalia.css` from the wallpaper-M3 palette, injects the `@import` into gtk.css and swaps gsettings `adw-gtk3`↔`adw-gtk3-dark` (GTK4 apps restyle live, GTK3 need a restart; `adw-gtk3` stays in desktop-niri systemPackages); btop stays off (home/terminal.nix owns it) and the `niri`/`kitty` ids stay off regardless — both would rewrite Nix-owned files; `settings.ini` stays HM-owned, home/theme.nix, `backdrop.enabled` (blurred niri overview), lucid-look shell port: Google Sans Flex (TTF vendored at `home/assets/fonts/` since 2026-11-14 — originally borrowed from the retired lucid input, ~/.local/share/fonts/noctalia/), ONE bar surface in capsule mode with explicit `capsule_group` left/center/right (three named bars would stack on the layer-shell top edge); GUI-tuned geometry harvested 2026-11-08: thickness 28, margins 5/20, strip `background_opacity 0.59` (the strip itself carries the frost via its client blur regions), pill fills at `capsule_opacity 0`, `scale 1.05`, `font_scale 0.9; workspaces widget in `minimal` style with empty workspaces hidden, `[widget.workspaces]` plus per-widget trims (`network`/`volume` label-less, volume scale 0.9), desktop widget cards off, short notification history (3h, overlay, max 2), slow monitor polling dock DISABLED by harvested live choice 2026-11-07 (geometry kept for a GUI re-enable), `glass` panels, `shell.lang = "de"` (upstream `de.json` catalog — no patch layer), `shell.animation.speed = 0.8` (re-tuned 2026-11-15; was 1.15), fade-only lock/wallpaper transitions (schema default picks from a fancy wipe/disc/stripes list at 1500ms), lockscreen widget layout (big clock + compact 400px password capsule — `box_width` pinned because the compact cap only applies when it is 0; still no per-widget `scale` key in v5.8.0 (desktop widgets included), but a `label` text widget exists since v5.5.0), built-in polkit agent (`shell.polkit_agent`), direct-fork app launches (`launch_apps_as_systemd_services = false`, instant) + `systemd.user.services.noctalia.Service.KillMode = "process"` — HM's X-Restart-Triggers restart the unit on every config change, and the default control-group KillMode killed every launched app at each switch, wallpapers from `~/Bilder/wallpapers` (user paths only — a store path dies at GC), night light 4500K, ENERGY timeline (2026-11-08 user spec; all inhibitor-aware): `idle.pre_action_fade_seconds = 0` — the 2s fullscreen Idle Dim fires before EVERY behavior incl. custom actions (live-probed), so it is off; idle behaviors `kbd-off` 60s (custom action: zero `platform::kbd_backlight` via brightnessctl, saving the level — double-fire safe — and `resume_command` restores it unless `msg status` reports locked) / `lock` 300s with 5s passwordless `lockscreen.grace_period_seconds` / `screen-off` 330s / `suspend` 1500s `lock_and_suspend` (battery baseline), plus `hooks` (TOML keys snake_case): `started`/`battery_charging`/`battery_discharging` all run one probe script that `noctalia msg config-set`s the suspend timeout to 5400 on AC — the 25 min battery / 90 min AC split; config-set persists that one key into the state layer (accepted trade-off, `started` re-derives it at every shell start), `session_locked` → kbd light off, `session_unlocked` → restore; the suspend→hibernate second stage remains hosts/yoga/yoga-s2h.nix (pure system-sleep hook, fires on this idle suspend like on any other), `lockscreen.lock_before_suspend`. NOTE: the GUI state layer (`~/.local/state/noctalia/settings.toml`, persisted since 2026-09) still WINS per-key over this config.toml — after a fresh-boot divergence, reconcile with `noctalia config export merged` |
| `git.nix` | Git config (delta wired into git via `enableGitIntegration` — without it delta sat unused on PATH, fixed 2026-12-10, GitHub SSH `insteadOf`, rebase on pull) |
| `opencode.nix` | Shared opencode config (models, providers, permissions, MCP; stock nixpkgs package since 2026-12-10) — opt-in per host via `opencode.enable = true`; impermanence persistence stays in the host files (`hosts/yoga/opencode.nix`). Since 2026-11-01 also deploys the portable document skills (`home/opencode-skills/` docx/pdf/pptx/xlsx → `~/.config/opencode/skills/`, ZCode citation sections stripped — see `~/nixos-knowledge/opencode-migration.md`, local-only), exposes `glm-5.3` (high) on the zai-coding-plan provider, and carries the bash allowlist curated from the ZCode ruleset export (frequency-ranked read-only + build-gate commands; `nix flake update`, sops, switch/boot and `test-suite vm/full` stay ask-gated), plus last-match override rules since 2026-12-10 (`find * -delete*`/`-exec`/`-execdir`, `fd` exec forms and `rg *--pre*` → ask; `cat`/`head`/`tail` on `*.env*` → deny with a `.env.example` carve-out — HM serializes the keys alphabetically, and every override sorts after its broad rule, which opencode's "last match wins" needs) |

Host-specific home additions go in `hosts/<name>/home.nix`.

---

## Secrets (SOPS)

- **Config:** `.sops.yaml` — every file encrypted to the operator key + the host's own identity (two exceptions pending §3 re-encryption: `latitude.yaml`, `nix-media.yaml`)
- **Secrets:** `secrets/hosts/{yoga,latitude,nix-media,nix-media-litellm,nix-media-silo}.yaml` (`dk_password_hash` is load-bearing on every host — modules/core/users.nix; the litellm + silo sidecars exist because `nix-media.yaml` is still encrypted to the retired admin key — new nix-media secrets go into side files until the SOPS_RUNBOOK.md §3 re-encryption)
- **Usage:** Imported via `modules/features/sops.nix`, accessed as `config.sops.secrets.<name>.path`
- **Operator key:** `age1ff0ly0tej0yk39ycfq0dz0skmvqhe3tzuhdyaq2hkl52enu68sqqrr90s2` (private on yoga, `~/.config/sops/age/keys.txt`)
- **Host identities:** yoga = ssh-derived (`method = "ssh"`, no key.txt — identity is the persisted SSH host key); latitude + nix-media = classic `key.txt` on-device
- **Full reference:** `SOPS_RUNBOOK.md` (editing, re-encryption, rotation, troubleshooting)

---

## CI/CD (`.github/workflows/`)

- **`ci.yml` — push/PR gate (since 2026-10-19):** `nix flake check` (statix, deadnix, nixfmt) + dry-run build of every host except `yoga-gnome` (same machine; covered weekly by bump.yml). Both steps run via `scripts/test-suite fast`, the same runner agents use locally (since 2026-11-26).
- **`bump.yml` — weekly input bump:** Trigger: weekly cron (Saturday 02:00 UTC — nix-media's autoUpgrade pulls it at 05:00 Europe/Berlin and stages it for the Sunday reboot; the laptops update manually via `update-safe`) + manual dispatch. Actions: Update safe flake inputs → verify via `scripts/test-suite fast` (flake check + dry-run build of every host incl. `yoga-gnome`) → build the nix-media toplevel (its autoUpgrade applies unattended, so evaluation alone is not enough) → auto-commit of `flake.lock` (message carries `[skip ci]` so the push gate doesn't re-run the identical verification; `cancel-in-progress` off — the cron must never kill a long manual `include_lanzaboote` run). Formatting is NOT auto-applied: `nixfmt --check` in `nix flake check` fails the run on style drift, fixed by hand.
- **`.github/dependabot.yml` — action pin maintenance (since 2026-12-28):** monthly grouped PRs keeping the SHA pins + version comments in the three workflows current.

---

## Custom Packages (`pkgs/`)

| File | Package | Notes |
|------|---------|-------|
| `fluent-icon-theme.nix` | Fluent icons | Git main; nixpkgs version outdated |
| `zcode.nix` | ZCode | AppImage wrapper via `appimageTools.wrapType2`, pinned release |
| `mikromcp.nix` | MikroMCP | Fixed nix package for the MikroTik MCP server (no npx/network at runtime) |
| `is-on-ac.nix` | is-on-ac | AC-power probe (exit 0 = AC, 1 = battery) deduplicating the `is_on_ac()` shell function that `home/battery-refresh.nix`, `modules/hardware/ryzen-tdp.nix` and the noctalia power-profile hook (`home/noctalia.nix`) each carried (added 2026-10-19); matches `Mains` + `USB*` (the kernel's `USB_PD`/`USB_C`/`USB_DCP` charger types, added 2026-12-10) |

---

## Scripts

| File | Purpose |
|------|---------|
| `scripts/install.sh` | Host-agnostic NixOS installer: Disko, Btrfs snapshot, SSH key restore |
| `scripts/update-safe` | Safe update pipeline: pull, update inputs, lint, build, optional deploy |
| `scripts/test-suite` | Shared verification suite for all agents: `fast` (flake checks + dry-builds), `vm` (QEMU battery), `full`, `suggest` (changed-files → covering tests) |
| `scripts/power-probe` | Power/thermal measurement kit (2026-11-25 perf round): `sudo scripts/power-probe idle [secs]` / `load [secs] [--ryzenadj "args"]` — turbostat summary (PkgWatt/GFXWatt/PkgTmp/Bzy_MHz), battery watts, Tctl, fan RPM, stress-ng throughput; `--ryzenadj` pauses the ryzen-tdp watchdog for the run and restores it afterwards. Drives the TDP/EPP/zram decisions (deltas <0.3 W = noise) |
| `scripts/export-zcode-memory` | Mirrors the ZCode auto-memory archive (`~/.zcode/cli/memories/projects/*/memory/`) into `~/nixos-knowledge/<project>/` (hash suffix stripped; **local-only by design** — the `docs/` archive left the repo and its git history was purged 2026-11-29); `--check` reports drift, every run secret-scans the result |

### `install.sh` — Host-Agnostic Installer

```bash
bash scripts/install.sh <host>    # host is required: yoga, latitude, nix-media
```

The script detects host features by **flake-evaluating the pinned clone**
(`features.impermanence.enable`, `/persist` presence in `config.fileSystems`,
`disko.devices.disk != {}`, `features.sops.enable`/`.method`,
`features.secureboot.enable`) — NOT by grepping source. Reason: nixfmt's
multiline formatting once silently broke grep-based impermanence detection,
which would reinstall yoga without the `@blank` template → initrd emergency
shell on every boot.

- **Disko**: any `disko.devices.disk` → disko destroy,format,mount (pinned rev from flake.lock)
- **Impermanence**: creates the `@blank` snapshot (template dirs validated by the rollback script)
- **Credentials**: passwords are declarative from sops — `dk_password_hash` in
  `secrets/hosts/<host>.yaml` applies at FIRST boot (nothing is set at install
  time). The installer provisions the sops **identity**: method=ssh (yoga) uses
  the restored SSH host key; method=age (latitude, nix-media) restores
  `<backup>/sops/key.txt` or generates a fresh key at `/var/lib/sops-nix/key.txt`.
  Full backup layout: `ssh/` (host keys), `system/machine-id`, `sops/key.txt`,
  `sbctl/` (copy of `/var/lib/sbctl`), `user_ssh/`, `gnupg/`, `user_age/keys.txt`
  (admin sops key). Mount the backup outside `/mnt` (disko hides `/mnt/*`); on
  Secure Boot hosts the installer restores or creates the keystore BEFORE the
  wipe (a missing or odd keystore stops the run before any disk is destroyed),
  then copies it into the target and bind-mounts it where the install chroot
  looks, because lanzaboote signs during `nixos-install`.
  It then cross-checks the identity's derived age pubkey against the pinned
  yaml's `.sops.age` recipients and, on mismatch, prints the runbook fix steps
  (fresh keys are never recipients yet — expected on first enrolment).
- **Persist paths**: `/persist` in fileSystems → state restored to `/mnt/persist/system`, else `/mnt`
- **User uid/gid**: evaluated from the pinned config (`users.users.<user>.uid`, `.group`, `users.groups.<group>.gid`) — nix-media pins dk to 1001/982 (NFS anon mapping). When the group gid is unpinned (yoga/latitude — allocated at first boot), only the uid is chowned and the backup's group ownership survives

Flow: clone (pinned commit) → eval features → (optional Disko) → (optional @blank) → state restoration (SSH host keys, machine-id, sops identity, Secure Boot keystore, user data) → `nixos-install` → verification (bootloader; sops identity/recipient status — accounts lock at first boot if the identity chain is broken; GDM autologin still grants the desktop, sudo does not work until fixed)

### `update-safe` — Safe Update Pipeline

```bash
./scripts/update-safe <host> [build-only|test|boot|switch] [--pin <input>]... [--push]
```

Steps:
0. Pre-flight: refuses to start if `flake.lock` is dirty (an uncommitted lock from a previous run would collide with the next CI bump on nix-media's daily pull — hourly retry + ntfy spam)
1. `git pull --ff-only` — fast-forward only, no merge
2. `nix flake update` — updates nixpkgs, nixos-hardware, home-manager, sops-nix, disko, impermanence (+ every input named by `--pin`)
3. `nix flake check --impure --keep-going` — runs statix, deadnix, nixfmt checks
4. `nix build` — builds the host's toplevel derivation
5. Commits the updated `flake.lock` (pathspec-limited to that one file — other staged work in the tree is never swept in)
6. Optionally activates: `test` (temporary), `boot` (next boot), `switch` (live)
7. `--push` publishes the commit — without it, push manually; nix-media's daily `git pull --ff-only` only sees the bump once it is on main

Safe inputs are updated; locked inputs (lanzaboote, spotx-nix, noctalia, noctalia-greeter) are NOT updated by default. `--pin <input>` (repeatable) opts a pin into this run's update — e.g. `update-safe yoga boot --pin noctalia --pin noctalia-greeter` (since 2026-10-19). The former lucid refusal guard died with the lucid input 2026-11-14. Tag-pinned inputs (`lanzaboote`, `noctalia`, `noctalia-greeter`) have their release fixed in the `flake.nix` URL — `--pin` only re-locks that same tag, so a bump = edit the tag(s) first, then pass `--pin`. Only `spotx-nix` (lock-only pin) follows upstream through `--pin`.

### `test-suite` — Shared Verification Suite (added 2026-11-01)

One entry point for ALL agents (zcode, opencode, humans — protocol in AGENTS.md § Verification workflow (QC)):

```bash
./scripts/test-suite fast [host...]   # flake checks (statix/deadnix/nixfmt) + dry-builds; standing gate, no confirmation
./scripts/test-suite vm [name...]     # the 7-test QEMU battery (≈5–15 min each); agents must ask the user first
./scripts/test-suite full [host...]   # fast + vm
./scripts/test-suite suggest          # map changed files → covering VM tests + cost/recommendation
```

The seven tests (`nix build .#nixosTests.x86_64-linux.<name>` still works — the runner just wraps it): `litellm-gateway`, `ssh-firewall` (both `tests/litellm-firewall.nix`), `virbr0-firewall`, `zram-heal`, `yoga-s2h-logic`, `nix-media-upgrade-pipeline`, `host-units-smoke`. All import the REAL modules under test (only `sops-stub.nix` is a stub); `ssh-firewall` has imported `modules/core/openssh.nix` directly since 2026-11-01 (previously restated the nft rule inline and could drift). `suggest`'s mapping table lives in the script — keep it in sync when adding a test. Two standalone shell harnesses run without a VM: `tests/s2h-harness.sh` (the yoga-s2h hook against stubs) and `tests/yoga-wifi-heal-harness.sh` (the `yoga-wifi-resume-heal` unit script against stubs) — the latter has no other coverage, so run it after every edit to that script (usage + expected-results table in its header).

---

## Manual Pins & Manual Packages

Four flake inputs are deliberately **held back** — `scripts/update-safe` (without an explicit `--pin`) and the CI weekly bump never touch them. Each moves only on purpose, with the procedure below. (The former lucid/quickshell/dank-greeter/dux-shell desktop pins died with the Hyprland stack 2026-11-14 — their histories live on `archive/hyprland-lucid`.)

| Input | Pinned to | Why held | Bump procedure |
|---|---|---|---|
| `noctalia` | tag `v5.8.0` | The session shell on yoga — no upstream binary cache without follows, so its own nixpkgs rides along (second nixpkgs eval) | Edit the tag in `flake.nix` (paired with noctalia-greeter — edit both), then `nix flake update noctalia noctalia-greeter` re-locks them, then smoke-test shell AND greeter |
| `noctalia-greeter` | tag `v1.7.3` | Paired greetd greeter (own bundled wlroots compositor) | Same bump as `noctalia`: edit both tags in `flake.nix`, re-lock both together, then smoke-test greeter AND shell |
| `spotx-nix` | default-branch pin | Follows our nixpkgs, but its SpotX-Bash patch script must match nixpkgs' spotify version (exact revs live in `flake.lock` — check there, not here) | Only on failure: if `spotify-spotx` fails with `Nixpkgs Spotify X is newer than SpotX-Bash Y` after a nixpkgs bump → `nix flake update spotx-nix` (see Known Gotchas) |
| `lanzaboote` | tag `v1.2.0` | Owns Secure Boot (lanzaboote-tool runs every boot) — never routine | Edit the tag in `flake.nix` and get it onto main, then CI `workflow_dispatch` with `include_lanzaboote: true` (or `--pin lanzaboote`) re-locks it + Secure Boot smoke test. The toggle alone re-locks the same tag — it cannot advance the release |

**Stock package (no input):** `opencode` — `pkgs.opencode` from the nixpkgs pin (2.3.0 on 26.11; 2.4.4 exists only on nixpkgs-unstable) since 2026-12-10. The former upstream-flake pin (v2.4.1: own nixpkgs-unstable eval, `libstdc++` wrap in `home/opencode.nix`, per-tag build gate over the repeatedly stale vendored node_modules hash — root cause verified 2026-12-04) was retired; history lives in the flake.nix note where the input was. 2.3.0 verified compatible empirically (config parses; session export byte-identical vs 2.4.4 on a copy of the live DB).

**Manual package (not a flake input):** `pkgs/mikromcp.nix` — npm tarball pinned by version + hash, with a vendored `pkgs/mikromcp-package-lock.json` injected via `postPatch` (buildNpmPackage forwards it into the `fetchNpmDeps` FOD too — one hook feeds both). Bump = edit `version`, the `src` hash, `npmDepsHash` and re-vendor the lockfile from the matching repo tag (the repo stopped tagging after v1.9.0 — take the lockfile from npm's `gitHead` commit, e.g. via raw.githubusercontent). Nothing automatic touches it.

---

## Key Patterns to Follow

1. **Adding a new host:** Create `hosts/<name>/default.nix` + `home.nix` + `hardware-configuration.nix`, add to `flake.nix` outputs via `mkHost`.

2. **Adding a feature module:** Create `modules/features/<name>.nix`, import it in `modules/features/default.nix`, toggle per-host via `mkIf`.

3. **Adding a custom package:** Create `pkgs/<name>.nix`, add it to the overlay in `flake.nix` (`colloidFluentOverlays`), and consume via `pkgs.<name>` in home-manager or system packages.

4. **Secrets:** Add to `secrets/hosts/<host>.yaml` via `sops secrets`, reference in modules via `config.sops.secrets.<name>.path`.

5. **Impermanence:** Add persistent directories to `hosts/<host>/home.nix` under `home.persistence."/persist".directories`.

---

## Common Commands

```bash
# Build and switch
sudo nixos-rebuild switch --flake .#$(hostname)

# Update inputs
nix flake update

# Lint and check (pass files explicitly — bare `nix fmt` fails)
nix fmt <changed-files> && nix flake check

# Safe update (full pipeline)
./scripts/update-safe yoga switch

# Shared verification suite (fast = lint + dry-builds, vm = QEMU battery)
./scripts/test-suite fast
./scripts/test-suite suggest

# Fresh install
bash scripts/install.sh yoga
```

---

## Impermanence — How It Works (yoga only)

The root filesystem uses **split Btrfs subvolumes**:

```
Btrfs top-level (subvolid=5)
├── @           → mounted at /      — wiped on every boot
├── @blank      → empty template — read-only, never mounted
├── @nix        → mounted at /nix   — persistent
└── @persist    → mounted at /persist — persistent
```

**Boot sequence:**
1. `@blank` validated (exists, read-only, has required mount-point dirs)
2. `@` recursively deleted
3. Fresh read-write snapshot created from `@blank` → `@`
4. Persistent subvolumes (`/nix`, `/persist`) mounted on top
5. Impermanence module bind-mounts persist entries to their target paths under `/`

All persistent data lives on `/persist`. The `@` subvolume contains only the NixOS skeleton (symlinks into `/nix/store`, mount-point dirs, `/etc` files from `environment.persistence`).

**Required `@blank` directories:** `nix persist boot home etc tmp var var/log var/lib var/lib/sops-nix var/lib/sbctl` (`tmp` created with mode 1777)

**Two persistence scopes:**
- `/persist/system` — system state: service data (`/var/lib/*`), SSH keys, NetworkManager, machine-id
- `/persist` — user home dirs: desktop folders, config repos

**Adding a new Btrfs subvolume under `/`:** Add the mount-point dir to the validation list in `modules/features/impermanence.nix`, then update `@blank` (scratch mount `/tmp/btrfs-top`, like `install.sh` — never `/mnt`, the NAS automount lives under `/mnt/nas`). Rebuild `@blank` **empty**: snapshotting the running `@` into the template would bake that session's leftovers into every future boot (`install.sh` only gets away with it at install time, where it has just populated the pristine skeleton itself):
```sh
sudo mkdir -p /tmp/btrfs-top
sudo mount -t btrfs -o subvolid=5 /dev/mapper/cryptroot /tmp/btrfs-top
sudo btrfs subvolume create /tmp/btrfs-top/@blank-new
sudo mkdir -p /tmp/btrfs-top/@blank-new/{nix,persist,boot,home,etc,tmp,var,var/log,var/lib,var/lib/sops-nix,var/lib/sbctl}
sudo chmod 1777 /tmp/btrfs-top/@blank-new/tmp
sudo btrfs subvolume delete /tmp/btrfs-top/@blank    # skip if already gone
sudo mv /tmp/btrfs-top/@blank-new /tmp/btrfs-top/@blank
sudo btrfs property set -ts /tmp/btrfs-top/@blank ro true
sudo umount /tmp/btrfs-top
```

**Initrd constraint:** The rollback script runs in the systemd initrd. The module guarantees exactly `btrfs`, `mount`, `umount`, `chmod`, `mkdir` via `boot.initrd.systemd.storePaths` (`modules/features/impermanence.nix`) — write the script against those. Note that on 26.05 the systemd initrd *also* ships coreutils/systemd userspace by default (`initrdBin`), so more is available in practice, but don't rely on it; stick to the guaranteed set (plus bash builtins for control flow — no `grep`, `awk`, `sed`, `find`, `ls`).

---

## Known Gotchas

### Plymouth + AMD GPU (yoga)

`amdgpu` loaded in initrd unregisters `simpledrm` before Plymouth can attach. This causes the LUKS prompt to fall back to text mode with an 8s delay.

**Root cause:** `amdgpu` probes the GPU → calls `drm_aperture_remove_conflicting_framebuffers()` → simpledrm device torn down → Plymouth's `use-simpledrm` predicate finds no device → 8s timeout → text-mode fallback.

**Why cold boot works, reboot fails:** Cold boot loads amdgpu firmware from disk (~3-5s), simpledrm survives long enough. Reboot loads from CPU/RAM caches (<1s), simpledrm is gone before Plymouth starts.

**Current state:** amdgpu is kept out of the initrd by `hosts/yoga/default.nix`: a modprobe.d blacklist (`boot.initrd.systemd.contents."/etc/modprobe.d/no-amdgpu.conf"`) blocks udev modalias auto-load, and `boot.initrd.kernelModules = lib.mkForce [...]` pins the initrd allowlist (btrfs, dm_mod — kvm/kvm-amd moved to stage 2, 2026-10-24). Plymouth attaches to simpledrm deterministically. amdgpu loads normally after switch-root.

**Verification:**
```sh
# amdgpu must NOT be in initrd
sudo lsinitrd /nix/store/*-initrd-linux-*/initrd 2>/dev/null | grep amdgpu
# Should be empty

# Plymouth should attach to simpledrm
journalctl -b -o cat | grep -E "simple-framebuffer.*Registered|plymouth.*Attached"
# Should show simpledrm registering before Plymouth attaches
```

### linux-firmware yellow_carp DMCUB regression (yoga) — RESOLVED 2026-09-19

linux-firmware 20260910 (nixpkgs-26.05, Sept 2026) shipped a regressed `yellow_carp_dmcub.bin` (RH bugzilla 2532947): on Rembrandt iGPUs (yoga) the display froze/black-screened on blank/lock/suspend. Interim mitigation was a pin to the 20260810 snapshot (flake input `nixpkgs-firmware-pin` + overlay). Resolved by linux-firmware **20260916** (AMD revert); the pin was removed and the nixpkgs lock bumped in the same change. If a future firmware snapshot reintroduces DMCUB errors (`failed to load ucode DMCUB(0x3F)`), check [bugzilla 2532947](https://bugzilla.redhat.com/show_bug.cgi?id=2532947) and re-pin the same way.

### Retired desktop stack — Hyprland / Lucid / DMS / quickshell (2026-11-14)

The whole quickshell-based desktop stack (Hyprland + Lucid shell + DankGreeter, plus the DMS/dux-shell evaluation material) was **removed from main on 2026-11-14** when niri + Noctalia became the primary `yoga` attr. The complete stack, its inputs, the 19-patch lucid layer, the German dictionary, LUCID_RUNBOOK.md and the wrapped-quickshell overlay live on the **`archive/hyprland-lucid` branch** (and the `dux-shell` branch for DMS); full per-file documentation of that era is in that branch's REPO_OVERVIEW and the local-only agent-knowledge archive (`~/nixos-knowledge/nixos-config/` — pre-2026-11-29 copies of those records exist only in the local history-backup bundle).

Still-load-bearing mechanics that era produced (they govern the noctalia greeter/lock units the same way):

- **home-manager turns a unit's `Install.WantedBy=<target>` into a generated target fragment with `After=`+`Wants=` on that unit** — binding session services through WantedBy adds real ordering; plain `.wants` symlinks do not.
- **Lock-at-boot trap (2026-09-25, found on lucid):** a oneshot `WantedBy=graphical-session.target` with **no ordering of its own** gets an implicit `After=` FROM the target, so the target waits for it. A lock oneshot that waits on a shell unit which is itself `After=graphical-session.target` deadlocks the boot ~10 s. Rule: any unit wanted by a target that must wait for another unit wanted by the same target orders itself `After=` the target, never after the sibling — that is why `noctalia-lock-at-boot` (and the retired `lucid`/`dms` equivalents) carries `After=graphical-session.target`.
- `nixos-rebuild switch` does NOT pull newly-wanted units into an already-running target — after changing target bindings mid-session, start the unit manually or reboot.

### Media servers on nix-media — Silo primary, Jellyfin pinned fallback

**2026-12-01: Silo was promoted to primary media server** (it won the A/B comparison against Jellyfin). The promotion swapped the whole resource profile in `hosts/nix-media/docker.nix`: Silo gets 3.5 CPUs (was 2.0), a 6G tmpfs transcode/download scratch at `/var/cache/silo` (was 4G), systemd `IOWeight=8000`/`CPUWeight=1000`/`OOMScoreAdjust=-500` (was 100/100/500; set 2026-12-21 as docker flags `--cpu-shares=26193`/`--oom-score-adj=-500` — the systemd weights only ever covered the attached `docker run` client, see the QC note below), the `ntfy` critical-service list and the `DockerUnitFailed` alert (reworked 2026-12-21: the long-running units are now covered by `DockerUnitNotActive` + `DockerUnitRestartLoop`), plus the mid-transcode restart guard in `docker-image-refresh` (`docker-silo.service` + `docker top silo | grep ffmpeg`; process comm is `ffmpeg` from the bundled `jellyfin-ffmpeg`). Jellyfin was demoted to a pinned legacy fallback: `lscr.io/linuxserver/jellyfin:12.4ubu2604-ls60` (Jellyfin 12.4.0), 2.0 CPUs, 4G tmpfs, low IO/CPU/OOM priority, and it was removed from `docker-image-refresh` and both critical alert lists — so Sunday 03:00 never pulls or bounces it and its failure no longer pages. The pin was live-verified: the running image's repo digest `sha256:b1004453…` equals the `12.4ubu2604-ls60` index digest, while `latest` had already moved on to `ls61`. Landing-page card order is now explicit (`silo`, `audiobookshelf`, `grafana`, `jellyfin`) instead of alphabetical. Verified the same day: `scripts/test-suite fast` (flake check + all three dry-builds), `promtool check rules`, `caddy validate`, unit-text/eval probes, and `scripts/test-suite vm nix-media-upgrade-pipeline` (PASS). Two accuracy notes (QC 2026-12-04): the systemd weights are unit-cgroup-scoped — the container itself runs in dockerd's `docker-<id>.scope` (live-probed `/proc/<pid>/cgroup`), so the effective container limits are the `--cpus` caps and tmpfs sizes; and linuxserver.io build numbers (`lsN`) advance without a Jellyfin release change (ls60/ls61/ls62 are all 12.4), so check a tag's version prefix before treating a `latest` move as an upgrade — the box's local `latest` and `12.4ubu2604-ls60` tags still both point at the running digest `b1004453…`, so the pinned unit's first start needs no registry pull.

Historical versioning/upgrade notes (still relevant whenever the Jellyfin pin is deliberately bumped):

How 12.0 arrived: the host was powered off 2026-08-30 → 09-11, during which `:latest` moved to 12.0; at boot the unit found no local image (Monday `docker-prune --all` had removed it), pulled `:latest` = 12.0, and the schema migrated on first boot — the documented manual upgrade process was never followed and no pre-upgrade backup exists. **10.x is NOT a rollback path** (schema mismatch: "no such column" errors, verified 2026-09-19).

- Server serves at `/` (BaseUrl env is not applied); Caddy's `strip_prefix /jellyfin` is the working combo. The health-cmd probes `/health`.
- intro-skipper `DOCKER_MODS` removed 2026-09-19: ghcr.io returns 403 DENIED (project dropped the docker-mod); the plugin persists in `/config/data/plugins` and updates via its version-aware manifest repo (`https://intro-skipper.org/manifest.json`).
- Backup gap: only a single automatic zip from 2026-02-02 plus ad-hoc tars — enable Jellyfin's scheduled backup task before any deliberate X-major bump of the pin.
- Since 2026-10-31 `docker-image-refresh` digest-compares each image before restarting: unchanged digests are skipped (no more unconditional Sunday 03:00 bounce), and a **silo** restart is skipped while ffmpeg is mid-transcode — the weekly timer retries next Sunday. Since 2026-12-21 a failed pull no longer aborts the remaining images (the unit still exits non-zero → ntfy push), and a changed Silo image is backed up first: the container is stopped, `/home/dk/docker/silo/config` is copied to `/var/lib/silo-backups/pre-<timestamp>/` (2026-12-22: moved from `/home/dk/docker/silo/backups` — systemd-tmpfiles refuses root-owned entries across that chain's dk→root ownership flip) (the replaced image's registry digest sits beside it in `pre-<timestamp>.image`; ~4 copies kept, 2× size preflight) and only then is Silo restarted into the new image — if the copy fails, the `:latest` tag is moved back to the running image and the update is retried next week. Docker daemon gains `live-restore`, and both media containers gate on `/mnt/storage` via `RequiresMountsFor` (nofail disks otherwise let dockerd create empty bind-source dirs on the root FS). Container stdout logging stays on NixOS's journald driver (capped by the host's journald config) — json-file `log-opts` would crash dockerd (journald driver rejects them; VM-proven 2026-10-31).

### `nixos-rebuild switch` over Tailscale SSH dies mid-switch (nix-media) — 2026-11-15

`ssh nix-media 'sudo nixos-rebuild switch …'` (or running it inside an interactive Tailscale SSH session) dies with the transport: the switch's stop/start phase often restarts `tailscaled` (it was in the restart list on 2026-11-15), the SSH connection drops (exit 255), and `nixos-rebuild` is killed **after** stopping units but **before** starting them — leaving docker, caddy, prometheus, grafana, NFS, timers etc. all stopped on an otherwise-activated generation. Recovery is a reboot (boots the fresh generation cleanly).

Rule: run the switch **detached from the SSH session** — `sudo systemd-run --collect nixos-rebuild switch --flake ~/nixos-config` (watch progress via `journalctl -u` / `systemctl status run-…`), or inside `tmux`, or push and let nix-media's daily `nixos-upgrade` pull apply it.

### `StartLimit*` inside `serviceConfig` is silently ignored — 2026-11-15

`StartLimitBurst`/`StartLimitIntervalSec` are **`[Unit]`**-section keys. nixpkgs' systemd-lib dumps `serviceConfig` attrs verbatim into `[Service]`, where systemd logs `Unknown lvalue 'StartLimitBurst' in section 'Service', ignoring` and drops them — a warning in the journal, never a build failure, so the intended crash-loop tolerance silently never applied (bit all four docker unit overrides in `hosts/nix-media/docker.nix`; fixed same day).

Correct spelling: the top-level NixOS service options `startLimitBurst` / `startLimitIntervalSec` — systemd-lib renders those into `[Unit]` (`systemd-lib.nix` unitConfig map). Note the option is `types.int` in **seconds** (`startLimitIntervalSec = 300;` for the 5-min window), not a `"5min"` string. Catch such placements by rendering the unit: `nix eval --raw .#nixosConfigurations.<host>.config.systemd.units."<name>.service".unit.text | grep -n StartLimit`.

### GNU sed permutes arguments: bare leading script + later `-e` = "can't read s|…|g" — 2026-11-28

When any `-e` appears anywhere in a sed invocation, a **bare leading script argument is parsed as an input filename**, not a script: `sed "s|a|b|g" -e 'x' file` errors with `sed: can't read s|a|b|g` (exit 2) — while still processing `file` with the remaining scripts, so the damage is silent until something reads the output. Latent in the ONLYOFFICE cursor wrapper since the MimeType strip landed (ed2cca2, 2026-11-19); first exercised 2026-11-28 when a rebuild tried to build that derivation — it would have blocked the next `nixos-rebuild switch` (`system-path` failure). Fixed in `modules/features/onlyoffice.nix` by putting `-e` on both scripts; the `text/*` strip and path rewrite were verified on the rebuilt wrapper.

Rule: in generated build commands, give **every** sed script its own `-e`. Dry-build (`test-suite fast`) does not catch this class of bug — it evaluates but never builds the package — so wrapper/`runCommand` changes need a real targeted `nix build` to prove.

### NixOS 26.05 Breaking Changes

| Change | File | Fix |
|--------|------|-----|
| `services.resolved.extraConfig` removed | `modules/core/networking.nix` | Migrate to `services.resolved.settings` attrset |
| `gdm.wayland` removed (Wayland mandatory) | `modules/features/desktop-gnome.nix` | Delete `wayland = true` line |
| `programs.adb` removed | `modules/core/users.nix` | Use `pkgs.android-tools` in systemPackages |
| Grafana `secret_key` required | `hosts/nix-media/monitoring.nix` | ~~Set `secret_key = "<literal>"`~~ — sops-managed since 2026-11-26: ini carries `$__file{}` pointing at the sops-rendered `grafana_secret_key` (in `secrets/hosts/nix-media-silo.yaml`); the literal that used to be printed here is in git history, so rotate |
| `fastfetchMinimal` renamed | `hosts/nix-media/default.nix`, `home/terminal.nix` | Change to `fastfetch.minimal` |
| `nixfmt-rfc-style` renamed | `flake.nix` | Change to `nixfmt` |
| WinApps removed | `flake.nix`, `home/`, `hosts/yoga/` | Replaced by virt-manager/libvirt |
| opencode `libstdc++.so.6` missing | `home/opencode.nix` | Wrap binary with `LD_LIBRARY_PATH` pointing to `stdenv.cc.cc.lib` (moved from `home/terminal.nix` → `hosts/yoga/opencode.nix` → shared `home/opencode.nix` when opencode was extracted to a shared module); **resolved 2026-12-10** — opencode now comes from stock nixpkgs, whose own wrapper carries `LD_LIBRARY_PATH`, so the HM wrap was deleted together with the upstream-flake pin |
| Docker 28 marked insecure | `hosts/nix-media/docker.nix` | Moot — no pin ever landed (`git log -S docker_29` is empty, verified 2026-11-15); the locked nixpkgs defaults to docker 29.x (29.9.3 at audit time) |
| `environment.extraTerminfo` removed | `hosts/nix-media/default.nix` | Use `environment.enableAllTerminfo = true` (pulls kitty/ghostty/tmux/… terminfo outputs) |
| `hardware.cpu.*.updateMicrocode` defaults to plain `false` | `modules/hardware/default.nix` | Upstream decoupled it from `enableRedistributableFirmware` — the isPhysical branch now sets both vendors `mkDefault true` (verified against the pinned nixpkgs 2026-10-17; wrong-vendor ucode blob is inert) |

**First switch after upgrade requires reboot** — dbus-broker replaces dbus-daemon, needs full restart.

### Disko adoption without reinstall (latitude)

`hosts/latitude/disks.nix` generates mounts by GPT **partlabel** (`/dev/disk/by-partlabel/ESP`, `…/cryptroot`), but the pre-disko install was partitioned by the installer with no matching labels. Rebuilding the live system on the new config **before** fixing the labels produces an unbootable initrd (LUKS device never appears). Either reinstall via `scripts/install.sh` (disko sets the labels at format time), or relabel the existing partitions first — non-destructive, metadata only:

```sh
lsblk -o NAME,PARTLABEL,FSTYPE        # verify: partition 1 = vfat, 2 = LUKS
sudo sgdisk --change-name=1:ESP --change-name=2:cryptroot /dev/sda
```

The LUKS mapper name (`nixos`) and filesystems are untouched — only discovery paths change (by-uuid → by-partlabel) and `allowDiscards` is newly set on the LUKS entry.

### Suspend-then-hibernate (yoga)

A battery suspend opens a 2h s2idle window, then hibernates — at the first deadline whatever the lid says (single-deadline policy 2026-11-29; the 2026-10-19 open-lid two-window variant — window 1 re-suspend, window 2 hibernate — is retired). Implemented by the `yoga-s2h` system-sleep hook (`hosts/yoga/yoga-s2h.nix`, installed at `/etc/systemd/system-sleep/yoga-s2h`) — **not** by `HandleLidSwitch=suspend-then-hibernate`.

**Why not systemd's built-in s2h (systemd 260):** it never hibernated on this machine — silently. Validated against `src/sleep/sleep.c` (v260) plus the journal (2026-09-03..05):

- s2h suspends with a `CLOCK_BOOTTIME_ALARM` timerfd; the kernel derives the RTC wakealarm from it, truncated to whole RTC seconds, so the machine wakes up to ~1s **before** the µsec-precision timerfd deadline.
- After the wake, `custom_timer_suspend()` polls the timerfd with zero timeout: no `POLLIN` yet → `woken_by_timer=false` → `return 0` ("manual wakeup") with no journal message. Every `woken_by_timer=true` path leads to hibernation; the kernel journal shows zero `PM: hibernation: hibernation entry` lines across every deadline wake over three days.
- The lid is still closed, so logind re-applies `HandleLidSwitch` when its 30s resume holdoff (`HoldoffTimeoutSec`) expires → fresh s2h instance → new 2h (or 1h, when the discharge-rate estimate falls back to `SuspendEstimationSec`) window. Observed: nightly 2h loops, zero hibernations, ~30s awake per cycle — the source of the extra battery drain.
- The battery-estimation path is separately broken here: capacity reports in 1% steps, so long-interval discharge estimates round to 0 and are rejected (`BAT0: Failed to update battery discharge rate, ignoring: Numerical result out of range`), and the persisted rate `/var/lib/systemd/sleep/battery_discharge_percentage_rate_per_hour` held garbage. Matches upstream reports (systemd issues #33843, #35743); if fixed upstream, the built-in can be revisited.

**The hook instead:** on every battery suspend (lid or idle — both plain `suspend`) it stores a deadline in `/run/yoga-s2h-deadline` and arms every `/sys/class/rtc/rtc*/wakealarm` (write `0` first, then the epoch value). At the deadline on battery it hibernates whatever the lid says — a single deadline since 2026-11-29 (before that, lid-open idle suspends re-suspended at window 1 and hibernated only at the second consecutive window; retired because the first deadline is almost always a long absence: of the 49 timed suspends 2026-11-08..29, 53% returned within 2h, the rest stayed a median ~11h, and the break-even is cycle cost ≈1% vs sleep drain ≈0.4%/h ⇒ ~2.5h). On resume: more than 60s before the deadline → manual wake (lid open/AC: clear everything) or spurious wake (lid still closed on battery: clear only the RTC alarm, **keep the deadline** so hibernation time doesn't slide out 2h per wake; logind's holdoff re-suspends); within the window + still on battery → schedule the hibernate 3s out through the hook's own `hibernate` entry point — a transient unit re-enters the hook, which re-checks AC at fire time and only then execs `systemctl hibernate` (the 3s gap between decision and fire is awake time and would otherwise miss a late plug-in; the marker in `/run/yoga-s2h-decision` keeps hook-external callers out); deadline on AC → clear, stay awake (checked before any lid logic). The 60s tolerance makes the timer-vs-manual classification immune to the same second-granularity race that breaks systemd's implementation (the hook's deadline is whole seconds, same as the RTC alarm).

**AC-loss guard (2026-11-29):** a suspend that starts on AC arms no hibernate timer — and nothing wakes the machine when the power goes away mid-sleep (neither AC nor battery is a wake source in `/proc/acpi/wakeup` on this firmware; observed 2026-11-27/28), so it would s2idle (~0.25–0.5%/h) until the battery is empty and the session dies with it. `pre:suspend` on AC therefore arms an RTC check-in every 12h (`AC_GUARD=43200`, state in `/run/yoga-s2h-acguard`): still on AC → re-arm the next check-in and re-suspend via the `recheck` transient unit (~15s awake per cycle, the lockscreen may flash); on battery → hibernate immediately at/below `LOW_BAT=25%`, else open a normal 2h window. Woke well before the check-in: on AC, or with the lid open, it is the user — guard cleared, machine stays awake (the next idle suspend arms fresh state); a closed-lid early wake on battery counts as spurious and switches to the battery policy straight away. Decision log lines carry the raw readings (`[ac= bat=status/% lid=]`, plus `irq=` from `/sys/power/pm_wakeup_irq` on post:suspend) — added after the 2026-11-29 "hibernated while on power" report turned out to be two genuine battery windows (Nov 24 + Nov 25: discharging at the deadline, charging only after power-on) that took a journal-binary scan plus upower history to disprove.

Known limits: low battery alone does not trigger early hibernation (this firmware exposes no ACPI battery alarm — the reason systemd ran its estimation loop at all; only the AC guard's `LOW_BAT` branch hibernates early); if AC is plugged during suspend without waking the machine, it stays awake at the deadline (logged) rather than hibernating; the 15s recheck re-suspends even if the user walks up in exactly that gap (one ordinary suspend a keypress wakes).

**logind refuses sleep/reboot requests made from inside sleep hooks (systemd 260):** `systemctl hibernate` called by a `post suspend` hook is always rejected — logind holds `delayed_action` until the suspend *job* completes (`match_job_removed()`), and that happens only after the post hooks exit. First observed 2026-09-06 ("Call to Hibernate failed: Action suspend-then-hibernate already in progress"), and it applies equally to plain suspends and to reboot requests. Hence the hand-off to a transient unit (deferred 3s until 2026-12-15, started at once since — see below): once the old job is gone logind accepts the request, and — crucially — it re-arms `delayed_action` plus the 30s lid holdoff for the whole hibernate write, which is the only thing preventing logind from re-triggering the still-closed lid into a concurrent suspend mid-image-write (starting `systemd-hibernate.service` directly would dodge the refusal but lose exactly that protection; logind does not track directly-started sleep units). A failed/aborted hibernate self-heals via the same deferral: `post:hibernate` records a decision and schedules a 15s `recheck` self-invocation that re-evaluates lid/AC and executes it (see the abort-handling notes below); the AC-guard re-suspends ride the same `recheck` unit (decision `ac-guard`: always re-suspends — an AC sleep is nearly always an idle suspend with the lid open, so the lid cannot mean "user here"; the user case is the *early* wake, handled in `post:suspend` before any decision is recorded). **Fixed 2026-09-09:** the deferred unit runs the hook with `$1=recheck` and no `SYSTEMD_SLEEP_ACTION`, so the case word is `recheck:` — the old bare `recheck)` pattern never matched and the abort response silently never fired; the pattern is now `recheck:*)`.

**2026-12-15 — why the 3s timer went (logind 262.2):** three unattended windows in one day, zero hibernations, manual ones fine. `method_do_shutdown_or_sleep()` refuses every sleep request while `Manager.delayed_action` is set, and it stays set until the previous sleep *job* is retired (≈52s after a resume was observed), so one `systemctl hibernate` per window is not enough (`Action suspend already in progress, refusing requested hibernate operation`). The 30s lid holdoff is armed in `execute_shutdown_or_sleep()` on CLOCK_MONOTONIC *from the start of the suspend* — a slow way into sleep (the 25s `user.slice` freeze timeout; cause still open) uses it up before the machine sleeps, and logind re-applies the closed lid 1.3s after the next resume. That re-suspend froze the `--on-active=3s` timer (monotonic timers stand still in sleep) for a whole window and made the next `systemd-run` fail with `Unit yoga-s2h-hibernate.timer was already loaded`; transient timers also default to `AccuracySec=1min`, so "3s" could be a minute late regardless. Second bug: `post:suspend` deleted the deadline before the hibernate had run, turning a pre-empted window into a silent fresh 2h. The hook now starts the unit immediately (a stale instance is stopped first); the entry holds a `handle-lid-switch` **block** inhibitor (honoured by `manager_handle_action()` on the post-resume recheck too), waits for the lock to register and asks logind again every 3s, 30 tries; it cancels on AC or a lid opened meanwhile and gives up with a WARNING plus the usual 15s re-suspend. The deadline lives until `pre:hibernate` or give-up: an *expired* deadline at `pre:suspend` means the hibernate was cut short and earns a 120s retry (at most 3×, counter `/run/yoga-s2h-retries`) instead of a fresh 2h. `pre:suspend` stops frozen transient units but never touches a pending `reboot` decision. Recheck timers run at `AccuracySec=1s` and a refused `systemctl suspend` is logged. Harness: D1–D10, Q1–Q5, H3. Open: why the way into sleep got slow on 2026-12-14 (`Failed to freeze unit 'user.slice': Connection timed out`); diagnostics = `systemctl service-log-level systemd-logind debug` (resets on reboot) plus a `user.slice` freeze test.

**sleep.conf key names (systemd 260):** the mem_sleep selector is `MemorySleepMode=`, *not* `SuspendMode=` — that key does not exist and unknown keys are silently ignored. Symptom (2026-09-07 journal): every suspend logged `PM: suspend entry (deep)` → instant exit → `PM: suspend entry (s2idle)` — the firmware rejecting S3, then systemd's own <5s-retry falling back. With `MemorySleepMode=s2idle` systemd-sleep writes `s2idle` to `/sys/power/mem_sleep` directly. (`HibernateMode=` *is* valid; `/sys/power/disk` showed `[shutdown]` selected after the 2026-09-07 04:00 hibernate.) Verify after a rebuild+reboot: `systemd-analyze cat-config systemd/sleep.conf` and a single `PM: suspend entry (s2idle)` line per suspend in the journal.

**First full-cycle telemetry (night 2026-09-07, upower history `L21D4PE0`):** lid/idle suspend 02:00:22, RTC wake at 04:00:22 *to the second*, zram swapoff + image write (534018-page snapshot ≈ 2.0G, 7.6s prealloc, ~2min reclaim), powered off ~11h, resumed 14:58 with `amdgpu SMU is resumed successfully`. **Total battery cost: 35%→34% (≈1%), implying ~0.25–0.5%/h s2idle drain — S0ix is healthy on this machine (the `rtc_cmos.use_acpi_alarm=1` cmdline is load-bearing for that), and the 2h `DELAY` is cheap.** Perceived "10% lost overnight" was actually the hour *before* the suspend: an awake session at 9–25W (a rebuild at 00:48, heavy load to ~01:45, ~9W idle desktop until GNOME's idle-suspend fired at 02:00) burned ~22% in 70min — the suspend/hibernate path itself is not the drain.

**Operational: `nixos-rebuild test` does not restart logind.** After a `test` switch, the live logind keeps its old in-memory lid policy (observed via busctl: `HandleLidSwitch` still `suspend-then-hibernate` while /etc already said `suspend`). Every lid close then runs systemd's built-in s2h, whose in-progress state blocks the hook's hibernate on top of its own timer bugs. Fix: reboot (or `systemctl restart systemd-logind`) after changing lid/sleep policy via `test`.

**Hibernation image vs the swap stack:** the image must fit in free RAM after the kernel's own reclaim, and a compressed swap pool keeps swapped pages resident in RAM — under zram that caused the 2026-09-03 `-ENOMEM` (at ~9.5G in use the image (8.5G) exceeded freeable RAM (7.8G)). **zswap era (yoga, since 2026-12-14):** the hook flips `/sys/module/zswap/parameters/enabled` — `pre:hibernate` writes 0 (new swapped-out pages go straight to the file instead of the pool), `post:hibernate` writes 1 unconditionally (covers resumes AND in-place aborts; a runtime-disabled zswap leaves existing pool pages resident until fault-back, so a big pool still inflates the image and keeps its swapfile slots reserved — the accepted heavy-session envelope shift, see the 2026-12-14 round under Power tuning status). **zram era (history, superseded 2026-12-14):** `pre hibernate` swapped zram out to the disk swapfile (frees the compressed pool, removes those pages from the image). Re-enabling zram needed more than `swapon`: `swapoff` auto-resets the zram device to disksize 0, so `swapon /dev/zram0` fails with "could not read swap header" (journal 2026-09-06). `post hibernate` restarted `systemd-zram-setup@zram0.service`, whose ExecStop (`--reset-device`) + ExecStart (`--setup-device`) recreated size/algorithm/priority from the NixOS-generated `zram-generator.conf` — covering real resumes, failed and aborted attempts alike. Resume race (2026-10-18 19:59:11): ~22 ms after hibernation exit something re-initialized zram0 (correct size + lz4) before the hook's restart ran; the generator's first write failed with "Can't change algorithm for initialized device" (EBUSY) and never reached mkswap/swapon — zram swap stayed off until the next reboot, and with it the pre-hibernate zram swap-out would have been silently skipped. The hook settled 2s, skipped when zram was already swapped on, reset on a failed restart, and verified the actual swapon via `/proc/swaps` instead of trusting exit codes. All three zram failure modes (EBUSY, ENOENT-after-reset, resume race) are structurally gone with zswap — there is no device to tear down around the image; additionally, a logind-level hibernate REFUSAL (inhibitor, "Not enough swap space") is now caught: the `hibernate:` entry leaves an attempt marker that `pre:hibernate` consumes, so a surviving marker means no hook ever ran and the fallback re-suspends (lid closed, on battery) instead of leaving the laptop awake in the dark.

**amdgpu/TTM hibernate instability (2026-09-06 incident; ROOT-CAUSED 2026-10-16, see the re-arm bullet below):** the first-ever hibernate attempt aborted *in place* — snapshot allocated, amdgpu MODE2-reset mid-device-suspend, `syscore_resume` WARNING on the unwind, no image ever written. ~20 min later the kernel oopsed in `ttm_lru_bulk_move_tail` (NULL deref via `amdgpu_cs_ioctl`), and a subsequent `DRM_GEM_CLOSE` spun on the corrupted TTM spinlock until both CPUs hard-locked (power-cycle at 01:26). This is the TTM bulk_move use-after-free (CVE-2026-98166, introduced by commit `b2ed01e7ad3d`): at the time it was believed an unfixable amdgpu bug class (tracked as drm/amd #5470, #5703, #5517, #5715) and "unfixed through mainline 7.3-rc1" — but the actual fix (return-value check in `ttm_bo_swapout_cb`) landed 2026-09-09 and is in the running kernel. Mitigations applied (kept as hygiene):

- `/sys/power/image_size` capped at 4G via tmpfiles. This bounds the hibernation snapshot and thus how deep the pre-snapshot reclaim goes (the screen-dark wait): 2G gave 3.6× free-page margin (needed 860K pages, 3.1M available, 2026-09-07) but cost a 17-minute reclaim on a heavy session; 4G halves that while keeping >1.5× margin. The old ~5.9G kernel default only caused the 2026-09-03/06 ENOMEM aborts because a populated compressed pool kept swapped pages resident in RAM (zram era: the hook swapped the device out first; zswap era: the hook disables the pool, which stops new stores but does not drain it). Verify margins per attempt via the journal's "Normal pages needed: X, available pages: Y" lines; if Y/X drops toward ~1.2, lower the cap again. Closing memory-heavy apps before a manual hibernate still shortens the reclaim.
- `HibernateMode=shutdown` — power off via plain shutdown after writing the image, skipping the firmware's ACPI-S4 platform path (this firmware's ACPI layer is the same one with the broken S3 and the RTC wakealarm truncation bug). Verified applied on the successful 2026-09-07 cycle.
- **RESOLVED (2026-10-18): hibernation WORKS on 7.2.9 — the "every attempt aborts" narrative was an artifact of a broken abort detector.** The kernel INJECTS the hibernation off-time into CLOCK_BOOTTIME at resume, so after a real cycle `uptime == wall-since-boot` — which the old detector (and our whole September analysis method) interpreted as "never powered off ⇒ in-place abort". Two verified-real cycles on 7.2.9-zen1: 2026-10-17 13:49 (off ≈50s; tailscaled "slept 1m3s") and 2026-10-18 00:24 (off ≈10min; tailscaled "slept 10m59s", monotonic advanced 25.5s vs wall 659s) — the second was misclassified by the hook as a deep abort ("reboot pending"; survived because the lid was open). The `usb 3-3` WARN, `SMU is resuming` replay and same-second journal stamps are all NORMAL for a completed cycle (replayed kmsg records carry hibernate-time monotonic stamps; journald reads them at resume). Detector rewritten: real resume ⇔ BOOTTIME−MONOTONIC divergence grows by the off-duration (>10s); in-place abort ⇔ divergence unchanged + uptime growth >30s; monotonic via journalctl, detection skipped if unavailable. Flag re-armed (`HIBERNATE_ENABLED=1`). **Historical reclassification:** attempts on 7.2.9 were successes; the 2026-09-06 corruption and 2026-09-03 ENOMEM were real (pre-fix kernel); September 7.1.10/7.2.3 "aborts" can no longer be classified (journals rotated out past Sep 16) — the deciding question is physical: did the machine power off (fans/LED off, power button needed) in those rounds? September rounds read as "returned to desktop by itself", which genuine aborts would also look like — unresolved. The wake-pending hypothesis below was never tested and is moot. The Sep-6-class post-abort TTM corruption risk is fixed by CVE-2026-98166 anyway (14+ clean unwinds/resumes since, zero oopses).

- **Superseded hypothesis (2026-10-17, never tested — see RESOLVED above): wake-pending abort.** Independent review (Claude) of the handoff brief pointed at `create_image()`'s post-freeze `pm_wakeup_pending()` check: a wakeup event during the freeze window would skip image creation and unwind through *restore* callbacks **returning success** — no error lines, systemd never fails ("Wakeup pending" is debug-level since 2018). Its valuable contributions: proving "no device ever failed" (zero error lines across all journals) and — in the follow-up round — identifying that our "abort" readings were compatible with *successful* cycles, which led to the RESOLVED finding. The wake-source survey remains useful reference: `/proc/acpi/wakeup` shows five S4-enabled xHCI controllers (XHC0–XHC4) + GPP7; chattiest wake source is the Elan touchpad (`i2c-ELAN06FA:00`).

- **Superseded (2026-10-18) — re-parked 2026-10-17 under what turned out to be a broken abort detector; see RESOLVED above (attempt #14 was a success).** The CVE-2026-98166 fix was necessary but not sufficient for the *pre-fix* abort story. Attempt #14 (2026-10-17 13:49, supervised, lid open) ran on 7.2.9-zen1 — the first fix-bearing kernel ever attempted (all 13 prior failures were on pre-fix kernels: zen 7.1.10 ×10+, vanilla 7.2.3 ×3, see below) — and aborted **identically**: freeze-pass failure, `usb 3-3: WARN: invalid context state`, deep amdgpu unwind, `hibernation exit`, no image. Verdict: the CVE fix eliminated the *post-abort* TTM-corruption risk (Sep-6 delayed-oops class — 14 clean unwinds since, zero oopses), but the *abort* itself is a separate, quasi-deterministic failure in the amdgpu/ACPI S4 entry path on this hardware (1 fluke success in 15 attempts, Sep-7 04:00). Every USB-level and sequencing manipulation was already tried and is documented below — none changed the outcome. **While parked: suspend-only** (s2idle ≈0.25–0.5%/h), no RTC timer. **Do not re-arm while aborts persist** — unattended lid-close → 2h → hibernate → deep abort → auto-reboot (lid closed) → loop on fragile GPU state. Remaining cheap/untried levers, in order: drop `amdgpu.ppfeaturemask=0xffffffff` from the cmdline (PowerPlay features touch the suspend path; constant across all failures *and* the success, so a probe, not a known cause — check nothing relies on it first); kernel 7.3.y once it lands in nixpkgs (amdgpu S4/TLB work since 7.2); upstream report with the journal evidence. Standing rules unchanged: after any in-place abort, reboot promptly; abort detector requires uptime growth ≥30s AND wall-vs-uptime skew <60s; s2idle telemetry ≈0.25–0.5%/h (~3–4%/night).
- **Automated abort response (verified live 2026-09-07 22:02):** `post:hibernate` detects an in-place abort by the BOOTTIME−MONOTONIC divergence not growing past `RESUME_OFF_MIN` (10s), whatever the attempt took — no minimum attempt time since 2026-12-29, when the old `up_grew > 30s` gate was found to leave fast aborts without any response. This is necessary because the kernel can abort *and still return success* from the `/sys/power/state` write — at 2026-09-06 23:38 `systemd-hibernate.service` never entered failed state and logged no error, and a `systemctl is-failed` fallback could never fire either: the post hook runs inside `systemd-hibernate.service`, which is still `activating` until the hooks return (fallback removed 2026-12-29). Response is uniform (2026-12-30): an abort re-suspends and retries in 2h when unattended, or warns and stays up with the lid open/on AC. There is NO depth split — the former "SMU is resuming ⇒ reboot" marker fires on EVERY attempt, successes included (amdgpu runtime-resumes during snapshot preallocation; decoded live 12-29 00:42), so it carries no abort information, and the 22:02 "deep abort" — the split's only live proof — rested on exactly this marker (journals from that era are gone; retention reaches to Dec 18 only). No real abort exists in the retained journals to derive a better marker from. Caveat learned at 22:02: **`wall` does not reach a GNOME session** — an aborted manual hibernate just drops you back on the desktop looking "successful". Rule of thumb: if a manual hibernate returns you to the desktop instead of powering the machine off, it aborted — reboot promptly.
- Operational rule (still true for manual tests): **after any hibernate attempt that aborts in place (journal shows `hibernation exit` in the same boot, no power-off), reboot promptly** — the automated path covers unattended cycles, but a manually-triggered abort with the lid open only warns.

**Impermanence rollback vs hibernate resume:** `rollback-root` (initrd, `modules/features/impermanence.nix`) wipes and recreates `@` on every boot and originally had no ordering against `systemd-hibernate-resume.service` — on a resume boot the two raced (journal shows "Deleting subvolume" interleaved with the resume attempt), which would put a resumed session's writes into a deleted subvolume. `rollback-root` is now ordered `After=systemd-hibernate-resume.service`: on a real resume the kernel jumps into the restored image during that unit and the initrd (hence the wipe) never finishes; on normal boots the unit fails fast ("Image not found") and the wipe proceeds — ordering against a failed unit doesn't block.

**NixOS hook PATH pitfall:** system-sleep hooks run with a minimal PATH — `grep` was missing (`grep: command not found` in the journal) while `swapon` happened to resolve. The hook sets `PATH` explicitly via `lib.makeBinPath`.

**Agent pitfall — the ZCode shell does not see the host's `/etc`:** agent tool shells run sandboxed inside the ZCode fhsenv, which bind-mounts its own `/etc/systemd` (and friends) over the host paths (`findmnt /etc/systemd` shows a `zcode-…-fhsenv-rootfs` source; `sudo` is blocked by `no_new_privileges`). Checking live config files like `/etc/systemd/sleep.conf` from an agent shell therefore gives *wrong answers*. Host truth: journalctl output, `/run/current-system` / `/run/booted-system` store paths, and `/sys` (which passes through) — verify applied sleep config via the journal (`PM: suspend entry (s2idle)`, single line per suspend) rather than `systemd-analyze cat-config` from the sandbox.

**Prereq:** `resumeDevice` + `resume_offset=7697093` (via `btrfs inspect-internal map-swapfile -r /var/lib/swap/swapfile` — re-derive if the swapfile is ever recreated; stale offset = boots fresh instead of resuming, no corruption). A boot oneshot, `yoga-resume-offset-check` (`hosts/yoga/default.nix`, 2026-12-19), compares the two and fails loudly on drift.

### Switch restart tears down live zram swap (yoga/latitude, fixed 2026-10-19)

**Scope note 2026-12-14:** yoga has moved to zswap (`modules/features/zswap.nix`) — this section now applies to **latitude only**. It is kept: the zram module and its heal ExecStartPre remain in the fleet, and the history explains the s2h hook's former post:hibernate dance (now a sysfs flip).

A nixpkgs bump that changes `zram-generator` breaks zram swap at the next `switch`: nixpkgs already pins `restartIfChanged = false` on the `systemd-zram-setup@` template (`zram-generator.nix`, citing systemd/zram-generator#226 — after swapoff udev still holds the device, the reset EBUSYs, and the device stays initialized), so switch-to-configuration **skips** the service — but NOT the swap unit: daemon-reload regenerates `dev-zram0.swap` (the generated file embeds the generator's store path) and s-t-c restarts changed swap units unconditionally (a raw swap unit cannot carry the `X-RestartIfChanged` skip flag; `systemd.units.<name>` has no `restartIfChanged`/`dropins` options). The swap restart's `BindsTo` (bindings.conf) drags the pinned service down with it, and zram-generator cannot re-setup an already-initialized device — kernel: `Can't change algorithm for initialized device` (EBUSY on `comp_algorithm`). Every subsequent start fails the same way, so zram stays off (disk swapfile still active) until a manual reset or reboot; the s2h hook's zram re-create path hits the same stuck state.

**Fix** (`modules/features/zram.nix`, `hosts/yoga/yoga-s2h.nix`): a template-level `ExecStartPre` on `systemd-zram-setup@` (parameterized with `%i`) ensures a **fresh device** before every setup: if the device is initialized with no swap on it, reset it — and then, kernel 7.2.9 specifics — re-create it via `/sys/class/zram-control/hot_add`, because on this kernel a reset **removes the device entirely** (journal 2026-10-19 00:46: `zramctl --reset` → `zram: Removed device: zram0` → setup dies with ENOENT on `comp_algorithm`; the first staged heal, and the s2h hook's older manual reset, did exactly that). On kernels where a reset only clears the device, the hot_add step no-ops (device still present, disksize 0). The s2h hook's resume branch now just restarts the setup unit and lets the ExecStartPre own the whole dance. The template-level def inherits nixpkgs's `util-linux` PATH (`zramctl`). Recovery for a box with the device already missing: `new=$(sudo cat /sys/class/zram-control/hot_add)` (expect `0` → `zram0`), then `sudo systemctl start systemd-zram-setup@zram0.service dev-zram0.swap`.

**Adjacent trap — instance-level defs shadow upstream templates:** defining `systemd.services."systemd-zram-setup@zram0"` (instance-level) makes NixOS emit a standalone `systemd-zram-setup@zram0.service` containing only the overrides — no `ExecStart` — which **shadows** the upstream template for that instance. systemd then refuses the unit outright (`Service has no ExecStart=, ExecStop=, or SuccessAction=. Refusing.`) and every `dev-zram0.swap` start dies with "bad unit file setting" (generation 187, 2026-10-19). Rule: extend upstream template units at the **template** level (`"systemd-zram-setup@"`), never the instance level; `%i` carries the instance into Exec scripts.

### Power tuning status (yoga) — audited 2026-09-19, round 2 on 2026-11-25

Verified live on battery: `amd-pstate-epp` driver, governor `powersave`, EPP `balance_power` on all 16 CPUs — exactly the TLP intent (`hosts/yoga/default.nix`), nothing fights it. Remaining stack: ryzenadj caps (AC 50/60/50W, battery 15/25/15W via `modules/hardware/ryzen-tdp.nix` — note the STAPM writes are inert on Rembrandt, fast/slow are the effective caps), zen kernel + `nowatchdog`, zswap zstd with a 20% pool cap and the shrinker off (keeps the NVMe asleep; zram retired on yoga 2026-12-14), btrfs `noatime zstd:1 discard=async`, 15s dirty writeback, TLP built-ins (sound power-save, Wi-Fi powersave, runtime PM). TLP's own defaults already set `WIFI_PWR_ON_BAT=on` and `SOUND_POWER_SAVE_ON_BAT=1`; no need to spell those out per host.

**2026-11-25 round (see `scripts/power-probe` for the measurement kit):** system76-scheduler removed (its foreground boost needs desktop integration this fleet's shells don't provide; execsnoop + renice-on-every-exec were pure cost — user apps had sat at nice 9; an interim `sched_autogroup_enabled=0` pin in `kernel.nix` preserved the old value until 2026-12-19). TLP: `TLP_DEFAULT_MODE` deleted (legacy key, dead under `TLP_AUTO_SWITCH=2`), `CPU_BOOST_ON_SAV=0` added (makes the 1.9+ power-saver profile a genuine max-runtime mode: EPP `power`, platform `low-power`, ABM 3, boost off — switch with `sudo tlp power-saver`, back with `sudo tlp start`), `tlp-pd` D-Bus switcher enabled for yoga. ryzen-tdp log lines now name the effective fast/slow caps and the service logs `ryzenadj --info` (which shows STAPM LIMIT still at the firmware's 59.967 W right after a 50 W write — the on-device confirmation of the inert STAPM). zram gained an `algorithm` option (lz4 across the fleet at the time; the zstd A/B was declined — lz4 fits the use case) and `vm.watermark_scale_factor=125`. Brave: no Memory-Saver policy — `MemorySaverEnabled` is not a Brave policy (silently ignored; QC 2026-11-25), enable it in `brave://settings/performance`.

**Measured TDP verdict (power-probe load runs, on AC):** V0 (60/50 W @85 °C) ≡ V1 (60/54 @95) ≡ V2 (45/40 @80) within noise — sustained package power ~26–29 W and clocks ~3.1 GHz in **all** variants: the firmware's skin-temperature management (STAPM) governs sustained power on this SoC, so AC-side caps only shape the first ~30–60 s burst. V1 bought nothing but ran hotter; V2 peaked hotter (78 °C, its own target) at the same 3900 rpm fan ceiling for ~1.5 % less throughput. **V0 values stay unchanged**; the ryzenadj module's real effect is the battery caps (the 15 W slow limit binds *below* the firmware clamp) plus the Tctl cap. (All load runs were boost-off because of the leak below; the sustained verdict is unaffected by it — the clamp is power-based.) **Boost leak found live:** a power-saver visit left `boost=0` for the rest of the session (stress-ng flagged it; TLP leaves boost untouched in profiles with no configured value) — `CPU_BOOST` is now explicit per profile with **TLP 1.9.1's key names**: `CPU_BOOST_ON_AC=1 / CPU_BOOST_ON_BAT=1 / CPU_BOOST_ON_SAV=0`. Trap: the `_PRF`/`_BAL` spelling only exists from TLP 1.11 — 1.9.1 ignores unknown keys without warning, which silently re-opened the leak until QC caught it. power-probe got three live-tested fixes: the EXIT-trap restore is now scope-safe (a local var died before the trap ran, leaving custom limits + the watchdog off), `stress-ng --quiet` no longer suppresses the throughput metrics, and the battery column prints its state (on AC it is charge power, not system draw). Experiments closed by decision: EPP `dynamic` skip, zram zstd declined (lz4 stays), `scx_lavd` and `preempt=full` declined — lazy preemption stays.

**2026-12-10 round (zram cap):** yoga's zram drops from `memoryPercent = 100` to **75** (11.1G logical of 14.8G RAM — worst-case physical pool ~4.4G at desktop 2.5x ratios, ~6.9G at VM-ish 1.6x, vs 9.25G uncapped). Rationale: `memoryPercent` is the *uncompressed* device cap (nixpkgs docs), so 100% left the physical pool unbounded; the new boundary stays graceful because a FULL zram device is skipped by the swap allocator, which fails over to the disk swapfile (the 50%-era lockups were "no release valve" — the 16G file now is one). A physical `mem_limit` (`zram-resident-limit` in zram-generator 1.2.1) was evaluated and **rejected**: the kernel turns pool-limit exhaustion into write I/O errors (`drivers/block/zram/zram_drv.c` `zram_can_store_page` → -ENOMEM → `BLK_STS_IOERR`, `failed_writes++`) with no overflow to lower-priority swap — reclaim churns while the file sits idle, the same no-valve failure class. Side effect: the pre-hibernate zram swap-off spike (see "Hibernation image vs zram") is bounded tighter. Swapfile stays 16G + `resume_offset=7697093` unchanged (the windows11 VM is shut down before sleep, so the 24G growth scenario never happens — premise recorded 2026-12-10). zswap + 16G evaluated as the alternative and declined (keeps zram for battery NVMe sleep; if ever revisited: its cold-page aging needs `zswap.shrinker_enabled=1` — kernel default N — plus `max_pool_percent` and compressor cmdline params). **Superseded 2026-12-14:** yoga moved from zram to zswap entirely (`modules/features/zswap.nix`, s2h hook sysfs flips, `zram.enable = false` against the laptop profile's `mkDefault`) — the 75% cap and its graceful-full-boundary rationale are history; zswap's `max_pool_percent=20` (≈3.0G of 14.8G) is a TRUE physical cap and incompressible pages bypass to the file (no mem_limit-style I/O-error failure class), while the shrinker stays OFF (kernel default N — the NVMe-sleep reason above carries over verbatim). **Accepted envelope shift:** every pool page reserves a slot in the 16G swapfile and pool pages stay in the hibernation image (the pre:hibernate disable stops new stores but does not drain the pool), so a too-big heavy session can now end in a kernel ENOSPC abort — which the hook answers with its existing deep-abort policy (unattended reboot); under zram the whole file was free at image time. Typical sessions (anon ≈4G) keep a wide margin; levers if heavy sessions get tight: `features.zswap.maxPoolPercent` 10–15, or a 24G swapfile as a separate change (resume_offset re-derivation — stale offset = lost session). A logind-level refusal ("Not enough swap space") is caught by the hook's attempt-marker fallback (re-suspend instead of waking to an awake laptop).

**Panel refresh switch** (`home/battery-refresh.nix`, the one real lever added by the audit — ~0.5–1 W at light load): 120 → 60 Hz on battery. The panel's EDID carries a native `3072x1920@60` timing (verified by parsing `/sys/class/drm/card*-eDP-1/edid`; DRM exposes both 3072x1920 modes). The daemon compares the panel's ACTUAL refresh rate — probed every poll (niri: the `current_mode` index into `niri msg -j outputs`, `refresh_rate` in millihertz; GNOME: the ` CURRENT`-marked mode in `gnome-monitor-config list`) — against the desired one for the power state and re-applies on any mismatch, so AC transitions, lid reopen (the lid switch restores the configured 120 Hz mode) and compositor-side resets all self-heal within one poll. (Until 2026-10-24 it acted on remembered-state changes only, and a hibernate resume — which re-applies the configured 120 Hz mode on thaw — silently left the panel at 120 Hz on battery.) It never acts while the lid is closed (the panel is disabled — applying to a disabled panel is at best a no-op); the GNOME variant additionally refuses to run while any DP/HDMI output is connected because `gnome-monitor-config set -L` replaces the *whole* monitor configuration. Every session runs it as `systemd.user.services.battery-refresh` bound to `graphical-session.target` (since 2026-09-22). A failed probe or apply retries on the next poll instead of being swallowed. Caveat: gmc is `0-unstable-2023` against mutter's versioned DisplayConfig D-Bus API — if GNOME ever breaks it, the symptom is simply no switching (daemon logs an apply error), nothing else. niri attr (backend added 2026-11-07): the apply strings follow niri's exact-match grammar — resolution-only `3072x1920` (= highest rate, AC) and `3072x1920@60.000` (battery; plain `@60` would never match, three decimals required). GNOME backend (fixed 2026-12-10): mutter is exact-match too — `gnome-monitor-config set -m` needs the EDID mode ID with its three-decimal rate, so apply greps the `WxH@rate` tokens for the panel resolution out of `gmc list` and keeps the first rounding to the target Hz (no token = retry next poll); the panel `desktop.monitors` entry must carry an explicit scale (`-s` is passed verbatim, assertion-enforced). NIRI_SOCKET reaches the user manager because `niri-session` imports it. Gotcha learned the hard way during the trial: niri picks the panel's **preferred** mode when the output `mode` is omitted, and this EDID pins preferred at 60 Hz — "omitted = highest" is NOT a niri behavior, so `home/niri.nix` carries the explicit resolution-only mode. Since 2026-11-19 the niri output block also carries `variable-refresh-rate on-demand=false` (26.04 grammar — a bare `vrr on` node is rejected by the validate gate): VRR adapts within whichever mode the daemon selects (static content idles below the mode rate on battery, video hits its native rate); the daemon's probe reads the nominal `current_mode` rate, which VRR never changes, so the two compose. Revert: `desktop.battery-refresh.enable = false`.

**Idle policy** — the idle/energy timers live in the Noctalia energy timeline (`home/noctalia.nix` — kbd/lock/screen/suspend delays per power state, harvested from live settings 2026-11-08). Historical: the DMS spec (2026-09-22) was DPMS off / lock / suspend at 3/5/15 min on battery and 10/15/60 on AC, later Lucid's own Idle settings page — both shells are retired (`archive/hyprland-lucid`). Lid policy stays `profiles/laptop.nix` (suspend on battery, clamshell awake on AC — the fixed lid bind powers the internal panel off on AC). Charge cap (conservation mode) explicitly declined 2026-09-22: stays off.

**Browser video decode** (software decode costs 3–6 W on the 680M): Firefox ≥136 enables VA-API by default (156 in the lock — nothing to configure). Brave 1.95.101 is ≥1.85 (Wayland hardware decode default-on since Chromium issue 40225939); `hosts/yoga/home.nix` additionally pins a **single merged** `--enable-features=AcceleratedVideoDecodeLinuxGL,AcceleratedVideoEncoder,WaylandWindowDecorations,VaapiVideoDecodeLinuxGL` — Chromium keeps only the last occurrence of a repeated switch, so the insurance flag used to silently drop the nixpkgs wrapper's encoder/decorations features (brave://gpu, 2026-11-25). Runtime verification: `brave://gpu` must show "Video Decode: Hardware accelerated"; `chrome://media-internals` during playback must list `VaapiVideoDecoder`, not `VpxVideoDecoder`.

Deliberately **not** done (documented so it isn't re-litigated):

- `amdgpu.dcdebugmask=0x10` (disables PSR): popular 680M glitch "fix" that *costs* idle power — PSR is a power-saving feature and stays on.
- powertop `--auto-tune`, auto-cpufreq, system76-power: all conflict with TLP per linrunner.de/tlp/faq/conflicts.html.
- `CPU_BOOST_ON_BAT=0`, non-zen kernel: trades exactly the responsiveness this balance is built around.
- iGPU `power_dpm_force_performance_level=low` on battery (reported effective on the comparable Rembrandt ThinkPad Z13): small win, glitch risk; candidate implementation = extend `set-ryzen-tdp` (`modules/hardware/ryzen-tdp.nix`) which already has the AC/battery trigger plumbing.
- `PLATFORM_PROFILE_ON_BAT=low-power`: slightly more clock clamping under load than the current `balanced`.
- Battery charge cap: this EC has no `charge_control_end_threshold`, but Lenovo conservation mode exists at `/sys/devices/pci0000:00/0000:00:14.3/PNP0C09:00/VPC2004:00/conservation_mode` (reads `0` = off, 2026-09-19). It's a longevity feature (caps charge), not a runtime one, and changes charging behavior — offered 2026-09-22, declined by the user; only to be enabled on explicit request.

Expectations: 70 Wh battery with the 25 W battery cap ≈ 2 h under genuinely heavy load regardless of tuning; software tuning pays off in light load and browsing, where panel + iGPU dominate. s2idle drain 0.25–0.5%/h is healthy (see the suspend-then-hibernate section above).

### yoga WiFi: iwd band-flapping between mesh BSSIDs (mitigated 2026-10-06)

Symptom: constant 5GHz↔2.4GHz switching on the home mesh SSID (`FRITZ!Box 7590`, one SSID across several AVM/MikroTik radios) — 617 `roam-info` events in one boot (previous boots: 1–3), ping-ponging between exactly two BSSIDs. NetworkManager is exonerated (zero roam lines in its journal): with the iwd backend all roam decisions are iwd's (`roam-scan` → `ft-roaming`, 802.11r FT). Mechanism: both bands hover at iwd's default roam thresholds (-70 dBm 2.4GHz / -76 dBm 5GHz), so every roam-scan finds the other band marginally better. Fix (`hosts/yoga/default.nix`, `networking.wireless.iwd.settings`), retuned twice since — current values (2026-12-18): `RoamThreshold=-73`, `RoamThreshold5G=-78` (lazier roaming than the defaults; `CriticalRoam*` stays at defaults -80/-82 as the must-roam floor), `Rank.BandModifier5GHz=2.0` (5GHz bias when both bands are viable). History: 2026-10-06 shipped −74/−80/2.0, 2026-11-28 −73/−82/2.5; the rationale of each round sits in the comment above the settings. Option spellings per deployed iwd 3.12 `iwd.config(5)`: `RoamThreshold5G` and `BandModifier5GHz` — not "5Ghz". Dead ends already ruled out: NM per-connection `band=`/`wifi.powersave` are inert under the iwd backend (e5ca1e1); kernel-level wifi powersave was already off. Revert = delete the three new keys and re-switch; note the `/etc/iwd/main.conf` change needs `systemctl restart iwd` (or reboot) to apply — a switch alone may not restart the daemon.

### yoga WiFi: post-resume EC rfkill glitch can wedge iwd (2026-10-24)

Symptom: minutes after an s2idle resume, wifi drops (`deauthenticating … by local choice`, `CMD_TRIGGER_SCAN: Network is down`) and then EVERY connect — autoconnect, manual click, freshly typed PSK — fails instantly with iwd `connect-failed, status: 1` while the kernel logs ZERO auth frames (the requests die in userspace, so it is never a wrong password). iwd does not recover on its own; the lucid panel showed "Kein Passwort für dieses Netzwerk gespeichert.", which for a SAVED network is a red herring — NM's NoSecrets failure mapping, the credentials were intact throughout. Trigger: the `ideapad_wlan` platform rfkill (Lenovo EC) toggles after resume (`rfkill id 0 not found in a RFKILL_OP_CHANGE event` opens the incident in iwd's journal); fired twice on 2026-10-24 — 12:06 self-healed in 2 s, 22:49 wedged ~3 min. Heal: wifi off/on (rfkill cycle → iwlwifi firmware re-init → next connect succeeds in seconds). `129-wifi-connect-resilience` makes the panel honest (generic failure text + one silent retry) but a hard wedge still needs the manual toggle; no kernel-side fix — `ideapad_laptop` is load-bearing for conservation_mode sysfs. Diagnosis recipe: `journalctl -b -u iwd | grep -E 'rfkill|status: 1|state,'` plus `journalctl -b -u NetworkManager` around the event.

### yoga WiFi: deaf radio after an image resume (2026-12-18)

Second failure class, different signature: after resuming from the s2h hibernate the scan is EMPTY (toggle on, no networks listed), iwd sits in `autoconnect_quick` and never reaches `connecting`, the kernel logs nothing wrong, and an rfkill toggle re-loads the firmware without helping; only a reboot fixed it. Two traps here: the iwlwifi `WFPM_*_PD_NOTIFICATION` / `CNVI_SCU_SEQ_DATA` lines print at EVERY firmware load (healthy boots included) and are not evidence of anything, and this system's NetworkManager logs warnings/errors only, so an INFO-filtered query returns nothing. `yoga-wifi-resume-heal` (`hosts/yoga/wifi-heal.nix`) covers both classes. It waits a full 8s after the LATEST wake via wall-clock crossing detection (its instance is queued at sleep entry and therefore starts at the s2h RTC deadline wake, ~9s before the hibernation; the old `ActiveEnterTimestampMonotonic` re-wait never fired, and the radio cycle landed at T+0 of the image resume), leaves the radio alone while another sleep is already in progress, logs one `diag: visible=N state=… radio=…` line after a failed cycle, and escalates a deaf radio (visible=0) to an iwlwifi module reload (booted-system modprobe, sequential unload, exit code cross-checked against `/sys/module` because kmod returns non-zero even when the removal happened). First stop after any post-resume wifi problem: `journalctl -u yoga-wifi-resume-heal.service` — "reboot needed" in its output means the reload ran and did not help.

### Intel GPU Metrics (nix-media)

`intel-gpu-tools` 2.2→2.3 changed output format. The awk parser in `hosts/nix-media/monitoring.nix` was updated to handle the new format. If metrics break after an update, check the parser.

### HM activation vs shell-written gtk ini files (yoga) — 2026-09-24, historical

HM's `gtk.*` module generates `~/.config/gtk-{3.0,4.0}/settings.ini` as store symlinks. The retired Lucid shell's `envtool.py` rewrote those files at every shell start via atomic rename (write-temp + `mv`), replacing the symlink with a real file; on the next boot the HM activation tried to back the real file up to `settings.ini.backup`, found a stale `.backup` from a previous activation, and **aborted the entire activation**: no `~/.config/systemd/user/` at all → the shell never started and `XCURSOR_THEME` was unset. One failed `checkLinkTargets` takes down every HM-managed file, so unrelated symptoms pile up. (Historical fix: `gtk.enable` was gated off the lucid attr; the gate died with lucid — `gtk.enable = true` unconditionally again since 2026-11-14, which matches what the niri/Noctalia attr already ran: Noctalia's templates paint via `noctalia.css` + gsettings and don't atomically rewrite the HM-owned ini files.)

If activation ever fails at boot again, check `journalctl -b -u home-manager-dk.service` first: whatever is missing downstream usually has this single root cause.

### libvirt default network: never compare `virsh net-dumpxml` to authored XML raw (fixed 2026-09-30)

`virsh net-dumpxml` emits libvirt's *canonical* XML — it injects `<uuid>` and the bridge `<mac>` and reformats whitespace — so a raw string compare against the authored store file in `modules/features/virtualization.nix` never matched. The old drift guard therefore destroy/redefined the `default` network at **every boot** (and on every nixpkgs-bump unit restart, which changes the unit hash). Destroying the network unplugs the NIC of any running guest without re-attaching it — "VMs randomly lose networking" (observed 2026-09); the guard sat inert until the multi-guest refactor added a second DHCP reservation, the first real XML change.

**Fix:** both sides are normalized before comparing (strip `<uuid>`/bridge `<mac>`, squeeze whitespace); a real drift while domains are running is **deferred** — never unplug a running guest — and a 6h timer re-runs the check (the oneshot has no `RemainAfterExit` on purpose: a timer cannot re-run an active unit); `net-start` errors are no longer swallowed. First diagnostic when guests lose networking: `journalctl -u libvirt-default-network -b` — a destroy/undefine/define triple with no config change means the normalization regressed. A legitimate drift (guest added/removed in Nix) may destroy the network once on the next boot with no VMs running — by design.

### libvirt firewall backend auto-flips with nftables (fixed 2026-09-30)

`virtualisation.libvirtd.firewallBackend` defaults to `nftables` as soon as `networking.nftables.enable = true` — enabling the host nftables firewall (2026-09-13) silently switched libvirt's firewall backend as well and broke the default network's NAT: guests still got DHCP ("connected") but had no internet. The backend is now pinned to `"iptables"` in `modules/features/virtualization.nix`; its iptables-nft rules live in separate `LIBVIRT_*` chains and coexist with `inet nixos-fw`, which only ever replaces its own table. Symptom if unpinned again: VM "connected, no internet" while `virsh net-dhcp-leases` shows a valid lease. First diagnostic: `cat /var/lib/libvirt/network.conf`.

### virbr0 guest→host traffic vs the nftables input chain (hardened 2026-10-03)

The second half of the 2026-09-30 NAT incident: `inet nixos-fw` has policy drop and only trusted lo/tailscale0, and an ACCEPT in libvirt's iptables-nft table cannot override another table's drop — so DHCP/DNS from the bridge never reached the host dnsmasq (guests showed "identifying → unidentified network"). The initial fix trusted `virbr0` wholesale (`firewall.trustedInterfaces`), which let the Windows guest reach **every** host service. Now `modules/features/virtualization.nix` opens exactly the ports the default network needs via `firewall.interfaces.virbr0` (udp/67 DHCP, udp+tcp/53 DNS); everything else from the bridge stays dropped. Per-interface rules work with either NixOS firewall backend; `libvirtd.firewallBackend` is independent. Behavior is pinned by `tests/virbr0-firewall.nix` (`nix build .#nixosTests.x86_64-linux.virbr0-firewall`): a guest node on the same bridge must get a DHCP lease and DNS answers, and must NOT reach a canary host port. Symptom if the rules regress: guest "unidentified network" / no lease; first diagnostic `sudo nft list ruleset | grep virbr0`.

### spotify-spotx build fails after a nixpkgs bump — SpotX-Bash pin drift (laptops, added 2026-10-18)

`modules/features/spotify.nix` consumes `github:SpotX-Official/SpotX-Nix` with `nixpkgs.follows` — we build spotify-spotx against OUR nixpkgs' spotify, while the SpotX-Bash patch script rides SpotX-Nix's own lock (their bot re-aligns the two every ~6 h). If a nixpkgs bump ships a spotify newer than their currently-pinned SpotX-Bash supports, the spotify-spotx derivation fails the build loudly with `Nixpkgs Spotify X is newer than SpotX-Bash Y`. Fix: `nix flake update spotx-nix` (pulls their newer lock, which has the matching SpotX-Bash), re-stage `flake.lock`, rebuild. That is also why `spotx-nix` is deliberately NOT in `scripts/update-safe`'s input list — a blind update there could equally pull a SpotX-Bash ahead of a pinned-older nixpkgs; treat it like the other manual pins. `--premium`-style extra flags go through `features.spotify.spotxArgs` (build-time only; interactive/client-install options are rejected during a Nix build).


---

## Recovery Procedures

### Boot fails — "missing template snapshot"

`@blank` deleted or corrupted. From initrd emergency shell — rebuild it **empty**, never from `@` (that would carry the failed session's leftovers into every future boot):
```sh
mount -t btrfs -o subvolid=5 /dev/mapper/cryptroot /mnt
btrfs subvolume show /mnt/@          # diagnostic: is @ itself intact?
btrfs subvolume delete /mnt/@blank   # an error here is fine if already gone
btrfs subvolume create /mnt/@blank
mkdir -p /mnt/@blank/nix /mnt/@blank/persist /mnt/@blank/boot /mnt/@blank/home /mnt/@blank/etc /mnt/@blank/tmp /mnt/@blank/var/log /mnt/@blank/var/lib/sops-nix /mnt/@blank/var/lib/sbctl
chmod 1777 /mnt/@blank/tmp
btrfs property set -ts /mnt/@blank ro true
umount /mnt
exit
```

### Boot fails — "not a read-only snapshot"

`@blank` exists but lost its read-only flag. From initrd emergency shell:
```sh
mount -t btrfs -o subvolid=5 /dev/mapper/cryptroot /mnt
btrfs property set -ts /mnt/@blank ro true
umount /mnt
exit
```

### Boot fails — "missing required path"

A directory is missing from `@blank` (partition layout changed without template update). From initrd emergency shell — recreate the empty template with the required dir list (see "Required `@blank` directories" above):
```sh
mount -t btrfs -o subvolid=5 /dev/mapper/cryptroot /mnt
btrfs subvolume delete /mnt/@blank
btrfs subvolume create /mnt/@blank
mkdir -p /mnt/@blank/nix /mnt/@blank/persist /mnt/@blank/boot /mnt/@blank/home /mnt/@blank/etc /mnt/@blank/tmp /mnt/@blank/var/log /mnt/@blank/var/lib/sops-nix /mnt/@blank/var/lib/sbctl
chmod 1777 /mnt/@blank/tmp
btrfs property set -ts /mnt/@blank ro true
umount /mnt
exit
```

### General rule

Any error in the rollback script aborts the service → `OnFailure = "emergency.target"` → initrd emergency shell. `@` is never touched unless `@blank` passes all validations, so data is preserved.

---

## File Quick Reference

| Looking for... | Go to... |
|----------------|----------|
| How a host is built | `lib/mkHost.nix` |
| Boot configuration | `modules/core/boot.nix` |
| Desktop environment | `modules/features/desktop-gnome.nix` |
| niri session / Noctalia | `modules/features/desktop-niri.nix` + `home/niri.nix` + `home/noctalia.nix` |
| Theme/dark mode | `home/theme.nix` |
| Terminal/shell | `home/terminal.nix` |
| Browser config | `home/browsers.nix` |
| Spotify (SpotX-patched) | `modules/features/spotify.nix` |
| Windows VMs (virt-manager) | `modules/features/virtualization.nix` |
| Disk layout (yoga, latitude) | `hosts/<name>/disks.nix` |
| Docker containers | `hosts/nix-media/docker.nix` |
| Monitoring stack | `hosts/nix-media/monitoring.nix` |
| Media-server service ports | `hosts/nix-media/media.nix` (`host.media.ports` — consumed by docker binds, Caddy targets, Prometheus scrapes) |
| SSH hardening (key-only, mgmt LAN) | `modules/core/openssh.nix` + `profiles/laptop.nix` |
| CI pipeline | `.github/workflows/ci.yml` (push/PR gate) + `bump.yml` (weekly bump) |
| Nix settings/caches | `modules/core/nix.nix` |
| User configuration | `modules/core/users.nix` |
| Tailscale VPN | `modules/features/vpn.nix` |
| Secure Boot | `modules/features/secureboot.nix` |
| SOPS secrets | `modules/features/sops.nix` |
| Impermanence module | `modules/features/impermanence.nix` |
| Custom packages | `pkgs/` |
| Flake definition | `flake.nix` |
