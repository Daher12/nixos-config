<div align="center">

```
 _   _ _____  _____  ____         ____ ___  _   _ _____ ___ ____ 
| \ | |_ _\ \/ / _ \/ ___|       / ___/ _ \| \ | |  ___|_ _/ ___|
|  \| || | \  / | | \___ \ _____| |  | | | |  \| | |_   | | |  _ 
| |\  || | /  \ |_| |___) |_____| |__| |_| | |\  |  _|  | | |_| |
|_| \_|___/_/\_\___/|____/       \____\___/|_| \_|_|   |___\____|
```

**A single flake, three machines, zero snowflakes.**

[![NixOS 26.05](https://img.shields.io/badge/NixOS-26.05-5277C3?style=for-the-badge&logo=nixos&logoColor=white)](https://nixos.org)
[![Lix](https://img.shields.io/badge/Lix-unpinned_latest-7E3FF2?style=for-the-badge)](https://lix.systems)
[![Flakes](https://img.shields.io/badge/Flakes-Enabled-41BAC1?style=for-the-badge)](https://nix.wiki/wiki/Flakes)
[![Home Manager](https://img.shields.io/badge/Home--Manager-Integrated-5277C3?style=for-the-badge)](https://github.com/nix-community/home-manager)
[![CI](https://img.shields.io/github/actions/workflow/status/daher12/nixos-config/bump.yml?style=for-the-badge&label=CI)](https://github.com/daher12/nixos-config/actions)

[Hosts](#-hosts) · [Architecture](#-how-the-flake-is-organized) · [Operating](#-operating-the-fleet) · [Docs](#-deep-dive-documentation)

</div>

---

## What this is

The complete, declarative configuration for my personal NixOS fleet — a laptop, a
legacy laptop and a headless media server — built from **one flake** and a shared
module library. Nothing is configured by hand on the machines; a fresh install is
`bash scripts/install.sh <host>` away, and every host boots from a
bit-for-bit reproducible closure.

Design principles, visible throughout the repo:

- **Layered modules over copy-paste** — `core` (always on) → `features` (toggled
  per host) → `hardware` (device drivers) → `profiles` (role bundles) → `hosts`
  (per-machine glue). One `mkHost` function assembles all of it.
- **Ephemeral root where possible** — the primary laptop wipes its root
  subvolume on every boot (Btrfs + impermanence); all state is explicitly
  persisted, everything else is disposable.
- **Secrets never in plaintext** — sops-nix with per-host identities, one
  encrypted file per machine.
- **Verified before deployed** — lint checks (`statix`, `deadnix`, `nixfmt`) and
  full dry-builds of all three hosts run on every input bump in CI.

---

## 🖥️ Hosts

| Host | Hardware | Role | Highlights |
|------|----------|------|------------|
| **yoga** | Lenovo Yoga 7 Slim Gen 8 (AMD Ryzen) | Primary laptop | niri + Noctalia (`.#yoga`) or GNOME 50 (`.#yoga-gnome`) · Secure Boot (Lanzaboote) · LUKS + Btrfs impermanence · Windows 11 VM · zswap + 16G swapfile |
| **latitude** | Dell Latitude E7450 (Intel) | Legacy laptop | GNOME · TLP · Disko (LUKS + ext4) · opencode |
| **nix-media** | Intel N100 Mini PC | Headless media server | Silo · Jellyfin (pinned fallback) · Audiobookshelf · Prometheus/Grafana · Caddy · NFS · Docker |

<details>
<summary><strong>📍 yoga — primary laptop (click to expand)</strong></summary>

Daily driver: encrypted, impermanence-wiped, secure-booted work machine.

- **Boot & disk:** Disko-declared GPT → LUKS → Btrfs with split subvolumes
  (`@` root, wiped from the read-only `@blank` template on every boot;
  `@nix` and `@persist` survive). systemd-boot replaced by **Lanzaboote
  Secure Boot**; Plymouth on simpledrm (amdgpu deliberately kept out of the
  initrd — see REPO_OVERVIEW § Known Gotchas).
- **Desktop:** two exclusive builds — niri + the Noctalia shell +
  noctalia-greeter (`.#yoga`) or GNOME 50 (`.#yoga-gnome`); switching
  desktops = rebuilding the other attr, no config edits. Colloid-Nord GTK
  theme, Fluent icons and Posy cursors are shared by both; Noctalia owns
  the idle/lock/energy timeline (kbd backlight, lock, screen, suspend).
- **Power:** custom suspend-then-hibernate sleep hook (`yoga-s2h`) working
  around systemd 260 firmware bugs; TLP; ryzenadj TDP profiles; automatic
  120→60 Hz panel switch on battery (both sessions). Hibernation works
  end-to-end (re-armed 2026-10-18 after the abort-detector fix; post-mortem
  in REPO_OVERVIEW).
- **Click'n'Load:** hoster CNL buttons decrypt locally — a socket-activated
  user listener impersonates JDownloader on `127.0.0.1:9666` (zero idle
  footprint: cold-starts per click, exits after 5 min idle; stdlib Python +
  openssl, no resident Python and no crypto package in the closure). Links
  land in the clipboard, the journal and `http://127.0.0.1:9666/last`;
  `cnl2-decrypt --html < form.html` one-shots pasted forms. No download
  manager, no browser extension (Brave's CNL Decryptor was removed with it,
  2026-12-05 — see `home/cnl2.nix`). Journal privacy: `CNL2_LOG_PASSWORD=0`
  logs `<hidden>` instead of captured archive passwords. Browser gate
  (Chromium ≥146 / Brave, verified live 2026-12-08): loopback requests
  need the per-site permission **"Apps on device"** — a separate grant
  from the "Local network" prompt (granting that one is NOT enough, and a
  dismissed prompt leaves nothing allowed). Per hoster origin: icon left
  of the address bar → Site settings → Apps on device → Allow → reload
  (direct route: `brave://settings/content/siteDetails?site=https://<hoster>`;
  the grant persists with the Brave profile, `hosts/yoga/home.nix`).
  Firefox ≥153 calls it "Device apps and services". Journal is quiet by
  default — one line per capture (`captured N link(s) from <source> via
  wl-copy`) plus warnings with reasons; `custom.cnl2.logLevel = "debug"`
  brings back the full trace (every request line with its page origin,
  preflights, per-URL and password lines) when a hoster misbehaves.
  Note: pages with CNL buttons probe `/jdcheck.js` on load, so merely
  visiting such a page cold-starts the listener (and its 5-min idle
  timer) — it may run more often than you click; the same probe is how
  any site can detect the listener, exactly as it can detect real
  JDownloader.

  <details><summary><strong>CNL2 fallbacks (no daemon needed)</strong></summary>

  One-shot CLI (works while the service is off):

  ```bash
  cnl2-decrypt --html < cnl-form.html   # paste the page's CNL2 form
  ```

  No-build openssl one-liner (any machine with openssl; assumes the 32-hex
  AES-128 form — `cnl2-decrypt` also handles 64-hex AES-256; handles both
  CNL2 padding styles — PKCS#7 never errors mid-stream here because we
  decrypt with `-nopad` and strip in post):

  ```bash
  key=$(grep -oE '[0-9a-f]{32}' <<< "$jk" | head -n1)
  printf '%s' "$crypted" | tr ' ' '+' | base64 -d \
    | openssl enc -d -aes-128-cbc -K "$key" -iv "$key" -nopad | tr -d '\0'
  ```

  Bookmarklet (AES-128 jk only, like the one-liner; zero footprint;
  WebCrypto needs an HTTPS page, strict CSP may block it, the CNL2 form
  must still be in the DOM — otherwise use the daemon). The
  append-random-block retry makes WebCrypto's PKCS#7-only decrypt handle
  zero-padded payloads:

  ```javascript
  javascript:(async()=>{try{const f=[...document.forms].find(x=>/addcrypted2|\/flash\/add/i.test(x.action))||document;const v=n=>f.querySelector(`[name="${n}"]`)?.value||'';const urls=v('urls'),jk=v('jk'),crypted=v('crypted'),pw=v('passwords');let out='';if(urls)out=urls;else if(jk&&crypted){const h=(jk.match(/return\s*\(?\s*['"]([0-9a-f]+)['"]/i)||[])[1];if(!h)throw Error('no jk key');const key=Uint8Array.from(h.match(/../g),x=>parseInt(x,16));const ct=Uint8Array.from(atob(crypted.replace(/ /g,'+')),c=>c.charCodeAt(0));if(!crypto.subtle)throw Error('WebCrypto unavailable (needs HTTPS)');const k=await crypto.subtle.importKey('raw',key,'AES-CBC',false,['decrypt']);try{const p=await crypto.subtle.decrypt({name:'AES-CBC',iv:key},k,ct);out=new TextDecoder().decode(p)}catch(e){}if(!out){const r=new Uint8Array(16);for(let i=0;i<2000&&!out;i++){crypto.getRandomValues(r);const b=new Uint8Array(ct.length+16);b.set(ct);b.set(r,ct.length);try{const p=await crypto.subtle.decrypt({name:'AES-CBC',iv:key},k,b);out=new TextDecoder().decode(p.slice(0,ct.length))}catch(e){}}}if(!out)throw Error('decrypt failed')}else{throw Error('no urls/jk+crypted in page')}const m=out.match(/[a-zA-Z][a-zA-Z0-9+.-]*:\/\//);if(m)out=out.slice(m.index);out=out.replace(/[\s\p{Cc}]+/gu,'\n').trim();if(!out)throw Error('no links found');try{await navigator.clipboard.writeText(out);alert('CNL2: copied '+out.split('\n').length+' link(s)')}catch(e){prompt('CNL2 links',out)}if(pw)prompt('CNL2 password (links are in the clipboard)',pw)}catch(e){alert('CNL2: '+e.message)}})()
  ```

  (The original bookmarklet's `fetch('/last')` fallback branch is dropped:
  the listener keeps `/last` CORS-dark, so a website page could never read
  the captured links anyway.)

  </details>
- **Virtualization:** libvirt/QEMU with virt-manager, SPICE USB redirection,
  a per-guest launcher with DHCP-reserved IP (`features.virtualization.guests`
  — currently one Windows 11 guest).
- **Agent tooling:** opencode + ZCode coding agents, MikroTik MCP server
  (optional), LiteLLM gateway module available.

</details>

<details>
<summary><strong>📍 latitude — legacy laptop (click to expand)</strong></summary>

Kept-simple second laptop: GNOME desktop, same home-manager setup as yoga,
Disko-declared ext4 + LUKS without impermanence. Intel-specific tuning (i915
fastboot/FBC), NVIDIA discretely disabled in firmware-level udev rules, and a
USB-wakeup suppressor service. (preload-ng file prefetching was removed
2026-11-18: upstream dormant since 2026-01, adaptive readahead is obsolete on
the SATA SSD.)

</details>

<details>
<summary><strong>📍 nix-media — media server (click to expand)</strong></summary>

Headless Intel N100 box serving media to the LAN and over Tailscale.

- **Media stack:** Silo (primary — won the A/B comparison, QSV hardware
  transcoding via `/dev/dri`, tmpfs transcode/download cache) and
  Audiobookshelf in Docker with resource limits, health checks and a weekly
  image-refresh timer. Jellyfin is pinned to the release it last ran
  (12.4) as a legacy fallback and excluded from auto-updates; media
  renaming tooling
  (`mnamer-tools` overview/picker + standalone `doer`).
- **Reverse proxy:** Caddy with automatic Tailscale HTTPS, serving a
  self-generating landing page (Silo first) plus a root-path Silo listener
  on `:8443` and `/jellyfin`, `/audiobookshelf`, `/grafana` sub-path routes
  (Jellyfin kept for old bookmarks/clients).
- **Monitoring:** Prometheus (node + cAdvisor + Docker + custom Intel GPU
  textfile collector), Grafana with a provisioned dashboard, Alertmanager →
  ntfy push notifications, smartd disk alerts, boot/failure notifications.
- **Storage:** two XFS disks pooled with MergerFS, NFS export to the fleet,
  read-ahead tuning for USB-attached rotational disks.
- **Ops:** daily 05:00 auto-upgrade (boot-staged; pulls the fleet repo first,
  so CI's weekly bump reaches this host unattended), Sunday idle-aware reboot
  with activity guards, weekly GC and Docker prune.

</details>

---

## ⚙️ How the flake is organized

<details>
<summary><strong>Directory map & layering (click to expand)</strong></summary>

```
nixos-config/
├── flake.nix            # inputs, host definitions, CI checks, dev shell
├── lib/mkHost.nix       # host builder: assembles the module layers
├── modules/
│   ├── core/            # always on: boot, nix, users, networking, ssh, audio…
│   ├── features/        # opt-in per host: desktop, impermanence, VPN, VMs,
│   │                    #   litellm, mnamer, sops, secureboot, tlp, zram…
│   ├── hardware/        # device-specific: AMD/Intel GPU, KVM, ryzen TDP
│   └── roles/           # server roles (media: NFS export)
├── profiles/            # role bundles: laptop, desktop-gnome, desktop-niri
├── hosts/               # per-machine config + home-manager glue
├── home/                # shared home-manager: browsers, terminal, theme, git
├── pkgs/                # custom packages: colloid-gtk, fluent-icons,
│   │                    #   zcode (AppImage), mikromcp, is-on-ac
├── secrets/             # sops-encrypted per-host secrets
├── tests/               # NixOS VM tests (7: litellm gateway, SSH firewall,
│   │                    #   virbr0 firewall, zram heal, yoga s2h logic,
│   │                    #   nix-media upgrade pipeline, host units smoke)
├── scripts/             # install.sh (fresh install), update-safe (safe
│   │                    #   updates), test-suite (shared agent QC)
└── .github/workflows/   # weekly input bump + lint CI, opencode PR bot
```

The `home/` directory also carries the desktop-shell layer: `niri.nix`
(scrollable-tiling compositor config) and `noctalia.nix` (the C++ shell with
its declarative TOML config + energy timeline).

Every host is one `mkHost` call in `flake.nix`:

```nix
yoga = mkHost {
  hostname = "yoga";
  mainUser = "dk";
  withHardware = true;                 # enables modules/hardware + firmware
  lix = true;                          # Lix (default) vs CppNix
  profiles = [ "laptop" "desktop-niri" ];  # yoga-gnome attr = desktop-gnome
  extraModules = [ ./hosts/yoga/default.nix ];
  hmModules   = [ ./hosts/yoga/home.nix ];
};
```

`mkHost` then stacks: core + features (always imported, `mkIf`-toggled) +
hardware (optional) + profiles + sops-nix / home-manager / disko wiring +
the shared package overlay. Feature modules expose `features.<name>.enable`
options, so per-host configuration reads as a short, self-documenting block.

</details>

<details>
<summary><strong>🔐 Secrets handling (click to expand)</strong></summary>

sops-nix with **one encrypted file per host plus side files for secrets that
need the current operator key** (`secrets/hosts/*.yaml` — yoga, latitude,
nix-media, nix-media-litellm, nix-media-silo) and per-host identities:

- **yoga** derives its identity from the persisted SSH host key
  (`method = "ssh"`) — nothing to provision, survives impermanence wipes.
- **latitude / nix-media** use a classic age `key.txt` on the device.
- Every file is *meant* to be encrypted to the operator key so it can be
  edited from the workstation — two files (`latitude.yaml`, `nix-media.yaml`)
  still carry the retired admin key until the SOPS_RUNBOOK §3
  re-encryption, which is why newer nix-media secrets live in side files.
- `dk_password_hash` is load-bearing on every host (declares the login
  password; `mutableUsers = false` everywhere).

Full architecture, re-encryption and rotation procedures: **`SOPS_RUNBOOK.md`**.

</details>

<details>
<summary><strong>🧪 Quality & testing (click to expand)</strong></summary>

- `nix flake check` runs **statix** (idiom), **deadnix** (dead code) and
  **nixfmt** (formatting) over the whole repo, plus the flake's schema and
  derivation checks (the hosts' full toplevel eval happens in the per-host
  dry-builds that follow).
- **NixOS VM tests** in `tests/` (7 of them — litellm gateway, SSH firewall,
  virbr0 firewall, zram heal, yoga s2h logic, nix-media upgrade pipeline,
  host units smoke), kept out of CI for speed and run explicitly through the
  shared runner: `scripts/test-suite vm [name…]` (`full` = fast tier + VM
  battery, `suggest` maps changed files to covering tests). AI agents follow
  the confirmation gate in AGENTS.md § Verification workflow (QC) before
  launching the battery.
- **CI** (`.github/workflows/`): `ci.yml` on every push/PR — flake check
  (statix, deadnix, nixfmt) + dry-build of every host except `yoga-gnome`
  (same machine as yoga; dry-built weekly by `bump.yml` instead), so hand
  edits are verified before they reach the fleet. `bump.yml` weekly (Saturdays 02:00
  UTC) — update the safe flake inputs → same verification → format →
  auto-commit. The locked inputs (lanzaboote, spotx-nix,
  noctalia, noctalia-greeter) only move deliberately — procedures in
  REPO_OVERVIEW § Manual Pins & Manual Packages; `update-safe --pin <input>`
  is the interactive path for them.
- `nix develop` provides a secrets/ops toolshell (sops, age, ssh-to-age, yq, jq).

</details>

---

## 🚀 Operating the fleet

```bash
# Rebuild the machine you're on
sudo nixos-rebuild switch --flake .#$(hostname)

# Update inputs the safe way (pull, update safe inputs, check, build, optional
# deploy; --pin adds a manual pin to the update list; the updated flake.lock is
# auto-committed after a successful build — pass --push to publish it, which
# is what lets nix-media's daily auto-upgrade pick the bump up)
./scripts/update-safe <host> [build-only|test|boot|switch] [--pin <input>] [--push]   # `nus` on both laptops

# Format & lint (nix fmt needs explicit file arguments)
nix fmt <changed .nix files> && nix flake check
```

<details>
<summary><strong>Fresh install on new hardware (click to expand)</strong></summary>

```bash
# Boot the NixOS minimal ISO, connect to the network, then:
sudo su
curl -fsSL https://raw.githubusercontent.com/Daher12/nixos-config/main/scripts/install.sh -o install.sh
bash install.sh <host>        # yoga | latitude | nix-media
```

The installer detects the host's needs by **flake-evaluating the pinned
clone** (Disko devices, impermanence, sops method — never by grepping
source), restores SSH host keys / machine-id / sops identity from an
optional backup USB path, and provisions declarative credentials:
`dk_password_hash` from sops applies at first boot, with the identity
cross-checked against the pinned sops recipients. Post-install
verification checks the bootloader and the sops identity chain.

</details>

---

## 📚 Deep-dive documentation

| Document | Contents |
|----------|----------|
| [`REPO_OVERVIEW.md`](REPO_OVERVIEW.md) | Per-file map of the whole repo, **Manual Pins & Manual Packages** (every held-back input + its bump procedure), impermanence boot sequence, and **Known Gotchas** (Plymouth/AMD initrd, the suspend-then-hibernate post-mortem, NixOS 26.05 migration notes) |
| [`SOPS_RUNBOOK.md`](SOPS_RUNBOOK.md) | Secrets architecture, re-encryption/rotation procedures, troubleshooting |
| [`AGENTS.md`](AGENTS.md) | Rules for AI coding agents working in this repo (conventions, verification workflow, house rules) |
| [`AGENTS-global.md`](AGENTS-global.md) | Machine-wide rules for opencode sessions on this user's machines |

---

<div align="center">

*NixOS — because reproducibility isn't optional.*

</div>
