<div align="center">

<img src="https://capsule-render.vercel.app/api?type=waving&color=0:5277C3,100:7E3FF2&height=220&section=header&text=nixos-config&fontSize=44&fontColor=ffffff&fontAlignY=36&desc=A%20single%20flake%2C%20three%20machines%2C%20zero%20snowflakes.&descSize=17&descColor=ffffff&descAlignY=58&animation=fadeIn" width="100%" alt="nixos-config" />

<br>

[![NixOS 26.11](https://img.shields.io/badge/NixOS%2026.11-5277C3?style=flat-square&logo=nixos&logoColor=white)](https://nixos.org)
[![Lix](https://img.shields.io/badge/Lix-7E3FF2?style=flat-square)](https://lix.systems)
[![Flakes](https://img.shields.io/badge/Flakes-41BAC1?style=flat-square)](https://nix.wiki/wiki/Flakes)
[![Home Manager](https://img.shields.io/badge/Home%20Manager-5277C3?style=flat-square)](https://github.com/nix-community/home-manager)
[![CI](https://img.shields.io/github/actions/workflow/status/daher12/nixos-config/ci.yml?style=flat-square&label=CI)](https://github.com/daher12/nixos-config/actions)

![disko](https://img.shields.io/badge/disko-6e7681?style=flat-square)
![impermanence](https://img.shields.io/badge/impermanence-6e7681?style=flat-square)
![sops-nix](https://img.shields.io/badge/sops--nix-6e7681?style=flat-square)
![Lanzaboote](https://img.shields.io/badge/Lanzaboote-6e7681?style=flat-square)
![niri](https://img.shields.io/badge/niri-6e7681?style=flat-square)
![Noctalia](https://img.shields.io/badge/Noctalia-6e7681?style=flat-square)
![Tailscale](https://img.shields.io/badge/Tailscale-6e7681?style=flat-square)

[Hosts](#-hosts) · [Architecture](#-how-the-flake-is-organized) · [Operating](#-operating-the-fleet)

</div>

---

## What this is

The complete, declarative configuration for my personal NixOS fleet — a laptop, a
legacy laptop and a headless media server — built from **one flake** and a shared
module library. Nothing is configured by hand on the machines: a fresh install is
`bash scripts/install.sh <host>`, and every host boots from a reproducible closure.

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

| ![yoga](https://img.shields.io/badge/yoga-5277C3?style=for-the-badge) | ![latitude](https://img.shields.io/badge/latitude-7E3FF2?style=for-the-badge) | ![nix-media](https://img.shields.io/badge/nix--media-41BAC1?style=for-the-badge) |
|:---:|:---:|:---:|
| *Lenovo Yoga 7 Slim Gen 8*<br>AMD Ryzen | *Dell Latitude E7450*<br>Intel | *Intel N100 Mini PC*<br>Intel |
| **Primary laptop** | **Legacy laptop** | **Headless media server** |
| niri + Noctalia · GNOME<br>Secure Boot (Lanzaboote)<br>LUKS + Btrfs impermanence | GNOME<br>TLP · Disko (LUKS + ext4) | Silo · Audiobookshelf<br>Grafana · Caddy · NFS |
| <sub>`#yoga` · `#yoga-gnome`</sub> | <sub>`#latitude`</sub> | <sub>`#nix-media`</sub> |

<details>
<summary><strong>📍 yoga — primary laptop (click to expand)</strong></summary>

Daily driver: encrypted, impermanence-wiped, secure-booted work machine.

- **Boot & disk:** Disko-declared GPT → LUKS → Btrfs with split subvolumes —
  `@` is recreated from a blank template on every boot, only `@nix` and
  `@persist` survive. systemd-boot replaced by **Lanzaboote Secure Boot**;
  Plymouth bootsplash.
- **Desktop:** two exclusive builds — niri + the Noctalia shell (`.#yoga`) or
  GNOME (`.#yoga-gnome`); switching desktops means rebuilding the other attr,
  no config edits. A shared theme (Colloid-Nord GTK, Fluent icons, Posy
  cursors), and Noctalia owns the idle/lock/energy timeline.
- **Power:** suspend-then-hibernate through a custom `yoga-s2h` sleep hook,
  TLP, ryzenadj TDP profiles, and an automatic 120→60 Hz panel switch on
  battery.

</details>

<details>
<summary><strong>📍 latitude — legacy laptop (click to expand)</strong></summary>

Kept-simple second laptop: GNOME desktop on the same home-manager setup as yoga,
Disko-declared LUKS + ext4 without impermanence, Intel-specific tuning (i915
fastboot/FBC), the NVIDIA dGPU disabled through udev rules, and a USB-wakeup
suppressor.

</details>

<details>
<summary><strong>📍 nix-media — media server (click to expand)</strong></summary>

Headless Intel N100 box serving media to the LAN and over Tailscale.

- **Media stack:** Silo with Intel QSV hardware transcoding and a tmpfs
  transcode cache; Audiobookshelf in Docker with resource limits, health checks
  and a weekly image refresh. Jellyfin stays as a fallback, and `mnamer-tools`
  renames and files incoming media.
- **Reverse proxy:** Caddy with automatic Tailscale HTTPS — a landing page,
  plus Silo, Jellyfin, Audiobookshelf and Grafana under sub-path routes.
- **Monitoring:** Prometheus (node, cAdvisor, Docker, a custom Intel GPU
  collector), Grafana with a provisioned dashboard, Alertmanager → ntfy push
  notifications, smartd disk alerts, boot/failure notifications.
- **Storage:** two XFS disks pooled with MergerFS, NFS export to the fleet,
  read-ahead tuning for USB-attached rotational disks.
- **Ops:** daily auto-upgrade, an idle-aware weekly reboot, weekly GC and
  Docker prune.

</details>

---

## ⚙️ How the flake is organized

```
nixos-config/
├── flake.nix           # inputs, host definitions, checks, dev shell
├── lib/mkHost.nix      # host builder: assembles the module layers
├── modules/
│   ├── core/           # always on: boot, nix, users, networking, ssh, audio…
│   ├── features/       # opt-in per host: desktop, impermanence, VPN, VMs,
│   │                   #   secure boot, TLP, zram, mnamer, sops…
│   └── hardware/       # AMD/Intel GPU, dGPU off-switch, KVM, Ryzen TDP
├── profiles/           # role bundles: laptop, desktop-gnome, desktop-niri
├── hosts/              # per-machine config + home-manager glue
├── home/               # shared home-manager: browsers, terminal, theme, git,
│                       #   niri + Noctalia
├── pkgs/               # custom packages: fluent-icon-theme, is-on-ac,
│                       #   mikromcp, zcode (AppImage)
├── secrets/            # sops-encrypted per-host secrets
├── tests/              # NixOS VM tests + the mnamer-tools battery
├── documentation/      # per-topic notes and upgrade logs
├── scripts/            # install.sh, update-safe, test-suite
└── .github/workflows/  # CI on every push, weekly input bump, opencode PR bot
```

Where things go: `modules/` is how something works, `profiles/` is what a class of machine wants (`mkDefault` values), `hosts/` is identity, hardware, deviations and one-off services.

Every host is one `mkHost` call in `flake.nix`:

```nix
yogaArgs = {
  hostname = "yoga";
  mainUser = "dk";
  withHardware = true;                          # enables modules/hardware + firmware
  profiles = [ "laptop" "desktop-niri" ];
  extraModules = [ ./hosts/yoga/default.nix ];  # + the nixos-hardware module
  hmModules = [ ./hosts/yoga/home.nix ];
};

yoga       = mkHost yogaArgs;
yoga-gnome = mkHost (yogaArgs // { profiles = [ "laptop" "desktop-gnome" ]; });
```

`mkHost` stacks core + features (always imported, `mkIf`-toggled) + hardware
(optional) + profiles + sops-nix / home-manager / disko wiring and the shared
package overlay. Feature modules expose `features.<name>.enable`, so per-host
configuration reads as a short, self-documenting block.

<details>
<summary><strong>🔐 Secrets handling</strong></summary>

sops-nix with one encrypted file per host (`secrets/hosts/*.yaml`) and
per-host identities:

- **yoga** derives its identity from the persisted SSH host key — nothing to
  provision, survives impermanence wipes.
- **latitude / nix-media** use an age `key.txt` on the device.
- `dk_password_hash` is load-bearing on every host (`mutableUsers = false`
  everywhere).

Architecture, re-encryption and rotation procedures:
**[`SOPS_RUNBOOK.md`](SOPS_RUNBOOK.md)**.

</details>

<details>
<summary><strong>🧪 Quality & testing</strong></summary>

- `nix flake check` runs **statix**, **deadnix** and **nixfmt** over the whole
  repo, plus the `mnamer-tools` test battery.
- **NixOS VM tests** in `tests/` (litellm gateway, SSH firewall, virbr0
  firewall, zram heal, yoga s2h logic, nix-media upgrade pipeline, host units
  smoke) are kept out of CI for speed and run explicitly through
  `scripts/test-suite vm [name…]` (`full` adds the fast tier, `suggest` maps
  changed files to covering tests).
- **CI** (`.github/workflows/`): `ci.yml` on every push and pull request —
  flake check plus a dry-build of every host except `yoga-gnome` (same machine
  as yoga, dry-built weekly by `bump.yml` instead). `bump.yml` weekly — update
  the safe flake inputs, verify every host plus a real build of `nix-media`
  (which applies the bump unattended), auto-commit the new `flake.lock`.
  Locked inputs only move deliberately (`scripts/update-safe --pin <input>`);
  see REPO_OVERVIEW § Manual Pins & Manual Packages.
- **Dependabot** (`.github/dependabot.yml`) — monthly grouped PRs keeping the
  SHA pins of the workflow actions current.
- `nix develop` provides a secrets/ops toolshell (sops, age, ssh-to-age, yq, jq).

</details>

---

## 🚀 Operating the fleet

```bash
# Rebuild the machine you're on
sudo nixos-rebuild switch --flake .#$(hostname)

# Update inputs the safe way: pull, update, check, build — deploy with
# switch/boot/test. The new flake.lock is auto-committed; --push publishes it.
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
source), restores SSH host keys / machine-id / sops identity from an optional
backup USB path, and provisions declarative credentials (`dk_password_hash`
from sops applies at first boot).

</details>

---

<div align="center">

*NixOS — because reproducibility isn't optional.*

</div>

<img src="https://capsule-render.vercel.app/api?type=waving&color=0:5277C3,100:7E3FF2&height=120&section=footer" width="100%" alt="" />
