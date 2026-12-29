#!/usr/bin/env bash
set -euo pipefail
# NOT 077: this umask is inherited by disko, by the @blank root-skeleton mkdir
# below and by nixos-install's activation. 077 left /etc and /home at 0700 in
# the template that becomes / on every boot (nothing repairs them at boot).
# Secrets get explicit modes instead (install -m / chmod below).
umask 022

# --- Usage ---

usage() {
  cat <<EOF
Usage: $0 <host>

Installs NixOS for the given flake host.

Available hosts:
  yoga        Lenovo Yoga 7 Slim Gen 8 (AMD)
  latitude    Dell E7450 (Intel)
  nix-media   Intel N100 Mini PC (media server)

Environment:
  USER_NAME       Primary user (default: dk)
  REPO_URL        Git repo to clone (default: https://github.com/Daher12/nixos-config)

Credentials:
  This script does NOT set login passwords. Accounts are declarative
  (users.mutableUsers = false) and take their hash from the sops secret
  dk_password_hash (secrets/hosts/<host>.yaml) at FIRST BOOT. The installer
  only provisions the host's sops identity so that decryption can succeed:
  method=ssh (yoga): the restored /etc/ssh/ssh_host_ed25519_key;
  method=age (latitude, nix-media): /var/lib/sops-nix/key.txt, restored from
  <backup>/sops/key.txt or freshly generated (fix steps printed if the
  identity is not yet a recipient of the pinned secrets yaml).

  Backup (optional; mount it outside /mnt - disko hides everything below /mnt):
    ssh/ssh_host_*        SSH host keys (yoga: this is also the sops identity)
    system/machine-id     stable machine identity
    sops/key.txt          sops age identity (method=age hosts)
    sbctl/                copy of /var/lib/sbctl (Secure Boot keystore)
    user_ssh/ gnupg/      the user's ~/.ssh and ~/.gnupg
    user_age/keys.txt     the user's sops age key (~/.config/sops/age/keys.txt)

Examples:
  $0 yoga
  $0 nix-media
  USER_NAME=dk $0 latitude
EOF
  exit 1
}

# --- Configuration ---

[[ $# -ge 1 ]] || usage
FLAKE_TARGET="$1"
USER_NAME="${USER_NAME:-dk}"
REPO_URL="${REPO_URL:-https://github.com/Daher12/nixos-config}"

# --- Helpers ---

die()     { echo "ERROR: $*" >&2; exit 1; }
info()    { echo "=> $*"; }
confirm() {
  read -rp "$1 [y/N] " r
  [[ "$r" =~ ^[Yy]$ ]] || die "Aborted"
}

# --- Pre-flight ---

[[ $EUID -eq 0 ]] || die "Run as root"

export NIX_CONFIG="experimental-features = nix-command flakes"

deps=(nix git mountpoint curl timeout nixos-install mount umount find findmnt realpath btrfs)
for cmd in "${deps[@]}"; do
  command -v "$cmd" >/dev/null || die "Missing required command: $cmd"
done

curl -fsS --connect-timeout 5 --retry 3 --retry-delay 2 https://github.com >/dev/null \
  || die "No internet or GitHub unreachable"

# --- Clone config (needed for host detection) ---

CONFIG_DIR="/tmp/nixos-config"
rm -rf "$CONFIG_DIR"
info "Cloning configuration..."
timeout 120 git clone "$REPO_URL" "$CONFIG_DIR" || die "Clone failed"

PINNED_COMMIT=$(git -C "$CONFIG_DIR" rev-parse HEAD)
info "Repo at commit: $PINNED_COMMIT"

# --- Detect host features (flake eval) ---
# Truth comes from the evaluated NixOS config of the pinned commit, not from
# grepping source files — nixfmt's multiline formatting silently broke
# grep-based impermanence detection once (yoga reinstalled without the
# @blank template = initrd emergency shell on every boot).

HOST_DIR="$CONFIG_DIR/hosts/$FLAKE_TARGET"
[[ -d "$HOST_DIR" ]] || die "Host '$FLAKE_TARGET' not found in hosts/"

nix_eval() {
  # nix_eval <config-attr-path> [apply-lambda]
  local attr="$1" apply="${2:-}"
  if [[ -n "$apply" ]]; then
    nix eval --json "$CONFIG_DIR#nixosConfigurations.$FLAKE_TARGET.config.$attr" --apply "$apply"
  else
    nix eval --json "$CONFIG_DIR#nixosConfigurations.$FLAKE_TARGET.config.$attr"
  fi
}

bool_flag() {
  local v
  v=$(nix_eval "$1" "${2:-}") \
    || die "Feature detection failed at config.$1 — flake broken at pinned commit?"
  [[ "$v" == "true" ]]
}

info "Evaluating host features from the pinned flake (first eval fetches inputs)..."

HAS_DISKO=0;          bool_flag disko.devices.disk 'd: d != {}'                          && HAS_DISKO=1
HAS_IMPERMANENCE=0;   bool_flag features.impermanence.enable                             && HAS_IMPERMANENCE=1
HAS_PERSIST=0;        bool_flag fileSystems 'fs: builtins.hasAttr "/persist" fs'         && HAS_PERSIST=1
HAS_SOPS=0;           bool_flag features.sops.enable                                     && HAS_SOPS=1
HAS_SECUREBOOT=0;     bool_flag features.secureboot.enable                               && HAS_SECUREBOOT=1
SOPS_METHOD="none"
if [[ $HAS_SOPS -eq 1 ]]; then
  SOPS_METHOD=$(nix eval --raw "$CONFIG_DIR#nixosConfigurations.$FLAKE_TARGET.config.features.sops.method") \
    || die "Could not evaluate features.sops.method"
fi

if [[ $HAS_PERSIST -eq 1 ]]; then
  PERSIST_SYSTEM="/mnt/persist/system"
else
  PERSIST_SYSTEM="/mnt"
fi

info "Host:         $FLAKE_TARGET"
info "Disko:        $([ $HAS_DISKO -eq 1 ] && echo 'yes' || echo 'no')"
info "Impermanence: $([ $HAS_IMPERMANENCE -eq 1 ] && echo 'yes' || echo 'no')"
info "sops:         $([ $HAS_SOPS -eq 1 ] && echo "enabled (method=$SOPS_METHOD)" || echo 'disabled')"

# The primary user's uid/gid come from the evaluated config, not assumptions —
# nix-media pins dk to uid 1001 / gid 982 (NFS anon mapping), so chowning
# restored user data to a hardcoded 1000:1000 would give it the wrong numeric
# owner. When the group gid is not pinned (yoga/latitude — allocated at first
# boot), it resolves empty and the chown below touches the uid only, keeping
# the backup's group ownership.
USER_UID=$(nix eval --raw "$CONFIG_DIR#nixosConfigurations.$FLAKE_TARGET.config.users.users.$USER_NAME.uid" \
  --apply 'u: if u == null then "1000" else toString u') \
  || die "Could not evaluate users.users.$USER_NAME.uid"
USER_GROUP=$(nix eval --raw "$CONFIG_DIR#nixosConfigurations.$FLAKE_TARGET.config.users.users.$USER_NAME.group") \
  || die "Could not evaluate users.users.$USER_NAME.group"
USER_GID=$(nix eval --raw "$CONFIG_DIR#nixosConfigurations.$FLAKE_TARGET.config.users.groups.$USER_GROUP.gid" \
  --apply 'g: if g == null then "" else toString g') \
  || die "Could not evaluate users.groups.$USER_GROUP.gid"
info "User:         $USER_NAME (uid=$USER_UID, group=$USER_GROUP gid=${USER_GID:-first-boot allocated})"

# --- Backup prompt ---

read -rp "Backup USB path (e.g. /media/usb, or none): " BACKUP_PATH
USE_BACKUP=1
if [[ "$BACKUP_PATH" == "none" ]]; then
  echo "WARNING: No backup - host keys, machine-id and sops identity are generated fresh."
  USE_BACKUP=0
else
  # A typo must not silently turn into "no backup" right before a disk wipe.
  [[ -d "$BACKUP_PATH" ]] || die "Backup path not found: $BACKUP_PATH (type 'none' to skip)"
  BACKUP_PATH=$(realpath "$BACKUP_PATH")
  # disko mounts the new root on /mnt, which would hide anything mounted below it.
  [[ "$BACKUP_PATH/" != /mnt/* ]] || die "Mount the backup outside /mnt (e.g. /media/usb)"
fi

MACHINE_ID_AVAILABLE=0
if [[ "$USE_BACKUP" -eq 1 ]]; then
  if [[ -f "$BACKUP_PATH/system/machine-id" ]]; then
    MACHINE_ID_AVAILABLE=1
  else
    echo "WARNING: system/machine-id not found - new ID generated on first boot."
  fi
fi

# --- Secure Boot keystore (sourced BEFORE the wipe) ---
# The keystore has to exist before nixos-install (see the block after the @blank
# snapshot). Sourcing it can fail - no keys in the backup, sbctl refusing, an odd
# layout - so it happens here, where a failure costs nothing: the disk is still
# intact and the backup is where it is.
SBCTL_SRC=""
if [[ $HAS_SECUREBOOT -eq 1 ]]; then
  if [[ "$USE_BACKUP" -eq 1 && -d "$BACKUP_PATH/sbctl/keys" ]]; then
    info "Secure Boot: using the keystore from the backup"
    SBCTL_SRC="$BACKUP_PATH/sbctl"
  else
    info "Secure Boot: no keystore in the backup - generating a fresh one"
    # create-keys writes this (running) system's /var/lib/sbctl: fine on the
    # amnesic installer ISO, never silently onto an installed system.
    [[ ! -e /var/lib/sbctl/keys ]] \
      || die "This system already has a keystore in /var/lib/sbctl - to reuse it copy /var/lib/sbctl to <backup>/sbctl; otherwise run from the installer ISO"
    nix shell nixpkgs#sbctl --command sbctl create-keys || die "sbctl create-keys failed"
    SBCTL_SRC=/var/lib/sbctl
  fi
  # The pinned lanzaboote signs with exactly these two files
  # (modules/features/secureboot.nix). Checking here turns a wrong layout into a
  # clear stop before the disk is destroyed.
  for f in keys/db/db.key keys/db/db.pem; do
    [[ -f "$SBCTL_SRC/$f" ]] \
      || die "Secure Boot keystore has no $f - not the layout the pinned lanzaboote signs with"
  done
fi

# --- Confirmation ---

if [[ $HAS_DISKO -eq 1 ]]; then
  echo "WARNING: This will DESTROY the disks defined in the ${FLAKE_TARGET} disko config."
else
  echo "WARNING: This will install NixOS to the mounted partitions under /mnt."
fi
confirm "Proceed with install?"

# --- Disko (conditional) ---

if [[ $HAS_DISKO -eq 1 ]]; then
  info "Resolving locked disko revision from flake.lock..."
  DISKO_REV=$(nix shell nixpkgs#jq --command \
    jq -er '.nodes.disko.locked.rev' "$CONFIG_DIR/flake.lock") \
    || die "Could not extract disko rev from flake.lock"
  [[ -n "$DISKO_REV" ]] || die "disko rev is empty - check flake.lock has a disko input"
  info "Using disko rev: $DISKO_REV"

  info "Running Disko..."
  nix run "github:nix-community/disko/$DISKO_REV" -- \
    --mode destroy,format,mount \
    --flake "$CONFIG_DIR#$FLAKE_TARGET" || die "Disko failed"
else
  info "Skipping Disko (no disko devices for this host)"
  info "Expecting partitions already mounted under /mnt"
fi

# --- Verify mount points ---

info "Verifying mount points..."
mountpoint -q /mnt || die "/mnt is not mounted"

if [[ $HAS_DISKO -eq 1 ]]; then
  # Disko hosts mount /boot and potentially /persist, /nix
  mountpoint -q /mnt/boot 2>/dev/null || echo "WARNING: /mnt/boot not mounted"
  if [[ $HAS_IMPERMANENCE -eq 1 ]]; then
    mountpoint -q /mnt/persist || die "/mnt/persist is not mounted (required for impermanence)"
    mountpoint -q /mnt/nix 2>/dev/null || echo "WARNING: /mnt/nix not mounted"
  fi
else
  # Non-disko: at minimum /mnt and /mnt/boot should be mounted
  mountpoint -q /mnt/boot 2>/dev/null || echo "WARNING: /mnt/boot not mounted"
fi

# --- @blank template snapshot (impermanence only) ---

if [[ $HAS_IMPERMANENCE -eq 1 ]]; then
  info "Creating @blank template snapshot..."

  # Find the Btrfs device — look for /dev/mapper/cryptroot (LUKS) or fall back to
  # the device backing /mnt
  BTRFS_DEVICE=""
  if [[ -b /dev/mapper/cryptroot ]]; then
    BTRFS_DEVICE="/dev/mapper/cryptroot"
  else
    # Find the device mounted at /mnt (or the first btrfs partition)
    BTRFS_DEVICE=$(findmnt -n -o SOURCE /mnt 2>/dev/null | head -1) \
      || die "Could not determine Btrfs device for /mnt"
    # findmnt prints "/dev/x[/@subvol]" for subvolume mounts; mount(8) wants the bare device
    BTRFS_DEVICE="${BTRFS_DEVICE%%\[*}"
  fi
  info "Using Btrfs device: $BTRFS_DEVICE"

  mkdir -p /tmp/btrfs-top
  mount -t btrfs -o subvolid=5 "$BTRFS_DEVICE" /tmp/btrfs-top \
    || die "Failed to mount Btrfs top-level subvolume"

  # Populate the root skeleton inside @ itself, not through /mnt, because /mnt/nix
  # and /mnt/persist are separate mounts and would otherwise hit @nix/@persist.
  mkdir -p /tmp/btrfs-top/@/{nix,persist,boot,home,etc,tmp,var/log,var/lib,var/lib/sops-nix,var/lib/sbctl}
  chmod 1777 /tmp/btrfs-top/@/tmp
  # 0755 by default again - only the two key dirs in the template stay root-only.
  chmod 700 /tmp/btrfs-top/@/var/lib/{sops-nix,sbctl}

  if btrfs subvolume show /tmp/btrfs-top/@blank >/dev/null 2>&1; then
    btrfs subvolume delete /tmp/btrfs-top/@blank \
      || die "Failed to remove existing @blank snapshot"
  fi

  btrfs subvolume snapshot -r /tmp/btrfs-top/@ /tmp/btrfs-top/@blank \
    || die "@blank snapshot creation failed"

  btrfs subvolume show /tmp/btrfs-top/@blank >/dev/null \
    || die "@blank snapshot verification failed"

  umount /tmp/btrfs-top || die "Failed to unmount Btrfs top-level mount"
  rmdir /tmp/btrfs-top
  info "@blank snapshot created"
else
  info "Skipping @blank snapshot (no impermanence)"
fi

# --- Credentials note (declarative passwords, applied at first boot) ---

info "Credentials: login passwords are NOT set at install time. The hash from"
info "secrets/hosts/$FLAKE_TARGET.yaml (dk_password_hash) applies at FIRST"
info "BOOT via sops - the identity is provisioned below, after state restore."

# --- State Restoration (System) ---

info "Restoring system identity..."

if [[ "$USE_BACKUP" -eq 1 ]] && [[ -f "$BACKUP_PATH/ssh/ssh_host_ed25519_key" ]]; then
  info "Restoring SSH host keys..."
  mkdir -p "$PERSIST_SYSTEM/etc/ssh"
  cp -a "$BACKUP_PATH"/ssh/ssh_host_* "$PERSIST_SYSTEM/etc/ssh/"
  chmod 600 "$PERSIST_SYSTEM/etc/ssh/"*_key
  chmod 644 "$PERSIST_SYSTEM/etc/ssh/"*.pub 2>/dev/null || true
  chown -R 0:0 "$PERSIST_SYSTEM/etc/ssh"
else
  echo "WARNING: No SSH host keys - new keys generated on boot."
  echo "  On method=ssh sops hosts the identity changes with them (runbook §5)."
fi

if [[ "$MACHINE_ID_AVAILABLE" -eq 1 ]]; then
  install -D -m 444 -o 0 -g 0 \
    "$BACKUP_PATH/system/machine-id" "$PERSIST_SYSTEM/etc/machine-id"
  info "Restored machine-id"
else
  info "Skipping machine-id - systemd generates on first boot"
fi

# --- SOPS identity provisioning (decrypt dk_password_hash at first boot) ---

SOPS_KEY_INSTALLED=0
SOPS_RECIPIENT_OK=0
SOPS_PUBKEY=""
FRESH_AGE_KEY=0

if [[ $HAS_SOPS -eq 1 ]]; then
  SECRETS_YAML="$CONFIG_DIR/secrets/hosts/$FLAKE_TARGET.yaml"
  [[ -f "$SECRETS_YAML" ]] || die "sops enabled but $SECRETS_YAML missing in the pinned clone"

  yaml_recipients() {
    nix shell nixpkgs#yq-go --command \
      yq '.sops.age[].recipient' "$SECRETS_YAML" 2>/dev/null || true
  }

  if [[ "$SOPS_METHOD" == "ssh" ]]; then
    # Identity IS the (persisted) SSH host key restored above.
    IDENTITY_KEY="$PERSIST_SYSTEM/etc/ssh/ssh_host_ed25519_key"
    if [[ -f "$IDENTITY_KEY" && -f "$IDENTITY_KEY.pub" ]]; then
      SOPS_KEY_INSTALLED=1
      SOPS_PUBKEY=$(nix shell nixpkgs#ssh-to-age --command \
        sh -c "ssh-to-age < $IDENTITY_KEY.pub" 2>/dev/null \
        | grep -o 'age1[a-z0-9]*' | head -1 || true)
    fi
  elif [[ "$SOPS_METHOD" == "age" ]]; then
    KEY_TARGET="$PERSIST_SYSTEM/var/lib/sops-nix/key.txt"
    if [[ "$USE_BACKUP" -eq 1 ]] && [[ -f "$BACKUP_PATH/sops/key.txt" ]]; then
      info "Restoring sops age key from backup..."
      install -D -m 600 -o 0 -g 0 "$BACKUP_PATH/sops/key.txt" "$KEY_TARGET"
      # install -D creates the parent dir 0755; keep the key dir root-only like
      # the fresh-key path below.
      chmod 700 "$(dirname "$KEY_TARGET")"
    fi
    if [[ ! -f "$KEY_TARGET" ]]; then
      info "No sops age key available - generating a fresh identity..."
      mkdir -p "$(dirname "$KEY_TARGET")"
      chmod 700 "$(dirname "$KEY_TARGET")"
      nix shell nixpkgs#age --command age-keygen -o "$KEY_TARGET" >/dev/null 2>&1 \
        || die "age-keygen failed"
      chmod 600 "$KEY_TARGET"
      FRESH_AGE_KEY=1
    fi
    if [[ -f "$KEY_TARGET" ]]; then
      SOPS_KEY_INSTALLED=1
      SOPS_PUBKEY=$(nix shell nixpkgs#age --command \
        age-keygen -y "$KEY_TARGET" 2>/dev/null \
        | grep -o 'age1[a-z0-9]*' | head -1 || true)
    fi
  else
    die "Unknown sops method: $SOPS_METHOD"
  fi

  if [[ $SOPS_KEY_INSTALLED -eq 1 ]] && [[ -n "$SOPS_PUBKEY" ]]; then
    # Captured before grepping: `producer | grep -q` can fail under pipefail
    # when grep exits on the first hit and the producer dies of SIGPIPE.
    sops_recipients=$(yaml_recipients)
    if grep -qx "$SOPS_PUBKEY" <<<"$sops_recipients"; then
      SOPS_RECIPIENT_OK=1
      info "sops identity OK: provisioned key is a recipient of the pinned yaml"
    fi
  fi
fi

# --- Secure Boot keystore into the target ---
# Must run AFTER the @blank snapshot so the root template stays empty.

if [[ $HAS_SECUREBOOT -eq 1 ]]; then
  # secureboot.nix bind-mounts this over /var/lib/sbctl at boot, so the installed
  # system keeps signing with the same keys. 0700 because impermanence applies
  # that mode only when it creates the dir.
  SBCTL_STORE="$PERSIST_SYSTEM/var/lib/sbctl"
  mkdir -p "$SBCTL_STORE"
  cp -a "$SBCTL_SRC/." "$SBCTL_STORE/"
  chown -R 0:0 "$SBCTL_STORE"
  chmod 700 "$SBCTL_STORE"
  find "$SBCTL_STORE" -name '*.key' -type f -exec chmod 600 {} +
  # The boot-time mount does not exist inside the nixos-install chroot, where
  # the key path resolves on the volatile root: mount the same directory there.
  if [[ $HAS_IMPERMANENCE -eq 1 ]]; then
    mkdir -p /mnt/var/lib/sbctl
    mount --bind "$SBCTL_STORE" /mnt/var/lib/sbctl \
      || die "Could not bind-mount the keystore at /mnt/var/lib/sbctl"
  fi
fi

# --- State Restoration (User) ---

info "Restoring user data for ${USER_NAME}..."

if [[ $HAS_PERSIST -eq 1 ]]; then
  USER_HOME="/mnt/persist/home/$USER_NAME"
else
  USER_HOME="/mnt/home/$USER_NAME"
fi

# Home and the two secret dirs keep 0700, the mode umask 077 used to give them.
install -d -m 700 "$USER_HOME" "$USER_HOME"/{.ssh,.gnupg}
mkdir -p "$USER_HOME"/{nixos-config,Documents,Downloads}

if [[ "$USE_BACKUP" -eq 1 ]]; then
  [[ -d "$BACKUP_PATH/user_ssh" ]] && cp -a "$BACKUP_PATH/user_ssh/." "$USER_HOME/.ssh/"
  [[ -d "$BACKUP_PATH/gnupg"   ]] && cp -a "$BACKUP_PATH/gnupg/."    "$USER_HOME/.gnupg/"
  # sops admin key: persisted on yoga, gone after a wipe unless restored.
  if [[ -f "$BACKUP_PATH/user_age/keys.txt" ]]; then
    install -D -m 600 "$BACKUP_PATH/user_age/keys.txt" "$USER_HOME/.config/sops/age/keys.txt"
  fi
fi

info "Cloning repo into user home (pinned to install commit)..."
timeout 120 git clone "$REPO_URL" "$USER_HOME/nixos-config" \
  || die "Repo clone into user home failed"
# main is pinned to the install commit. .git MUST stay: nixos-upgrade
# (maintenance.nix) runs `git pull --ff-only` hourly and update-safe
# commits its flake.lock updates against it — rm -rf .git here wedged
# autoUpgrade into hourly pull failures on fresh installs (fixed
# 2026-11-18; pulls fast-forward until the pin falls off main's history,
# which only a repo rewrite causes).
git -C "$USER_HOME/nixos-config" checkout -B main "$PINNED_COMMIT" \
  || die "Could not pin main to the install commit"

info "Fixing user permissions..."
# "uid:" with an empty group (unpinned gid) sets the uid and leaves the
# restored group ownership untouched — chown's documented syntax.
chown -R "$USER_UID${USER_GID:+:$USER_GID}" "$USER_HOME"
if [[ -d "$USER_HOME/.ssh" ]]; then
  chmod 700 "$USER_HOME/.ssh"
  find "$USER_HOME/.ssh" -type f       -exec chmod 600 {} +
  find "$USER_HOME/.ssh" -name "*.pub" -exec chmod 644 {} +
fi
if [[ -d "$USER_HOME/.gnupg" ]]; then
  chmod 700 "$USER_HOME/.gnupg"
  find "$USER_HOME/.gnupg" -type d -exec chmod 700 {} +
  find "$USER_HOME/.gnupg" -type f -exec chmod 600 {} +
fi

# --- Installation ---

info "Installing NixOS..."
nixos-install --no-root-passwd --flake "$CONFIG_DIR#$FLAKE_TARGET" \
  || die "nixos-install failed"

# --- Post-install verification ---

info "Verifying bootloader..."
[[ -d /mnt/boot/EFI ]] || die "/mnt/boot/EFI missing"
[[ -n "$(ls -A /mnt/boot/EFI 2>/dev/null)" ]] \
  || die "/mnt/boot/EFI is empty - bootloader install failed"
info "Bootloader installed"

# Accounts are declarative and locked at install time by design: sops secrets
# decrypt at FIRST boot (users.mutableUsers=false re-applies the hash from
# dk_password_hash then). What we CAN verify now is the sops identity chain.
FIRST_BOOT_CREDENTIALS_OK=1
if [[ $HAS_SOPS -eq 1 ]]; then
  if [[ $SOPS_KEY_INSTALLED -eq 0 ]]; then
    FIRST_BOOT_CREDENTIALS_OK=0
    echo "WARNING: no sops identity provisioned - first boot cannot decrypt"
    echo "  dk_password_hash. Accounts stay LOCKED (GDM autologin still grants"
    echo "  the desktop; sudo will not work until this is fixed)."
  elif [[ $SOPS_RECIPIENT_OK -eq 0 ]]; then
    FIRST_BOOT_CREDENTIALS_OK=0
    echo "WARNING: the provisioned sops identity is NOT a recipient of"
    echo "  secrets/hosts/$FLAKE_TARGET.yaml at pinned commit $PINNED_COMMIT.$([[ $FRESH_AGE_KEY -eq 1 ]] && echo ' (freshly generated key - expected until enrolled)')"
    echo "  First boot cannot decrypt dk_password_hash -> accounts stay LOCKED"
    echo "  (GDM autologin still grants the desktop; sudo will not work)."
  else
    info "First-boot credentials: OK (sops identity provisioned and enrolled)"
  fi

  if [[ $FIRST_BOOT_CREDENTIALS_OK -eq 0 ]]; then
    cat <<FIX

Fix from a machine holding ANY current recipient's key — the admin key on
yoga, or this device itself (see SOPS_RUNBOOK.md §3/§5 for the procedures):
FIX
    if [[ "$SOPS_METHOD" == "age" && -n "$SOPS_PUBKEY" ]]; then
      echo "  1. Add this recipient for secrets/hosts/$FLAKE_TARGET.yaml in .sops.yaml:"
      echo "       $SOPS_PUBKEY"
    else
      echo "  1. Derive the identity's recipient and add it in .sops.yaml"
      echo "     (method=ssh: ssh-to-age < ssh_host_ed25519_key.pub)."
    fi
    cat <<FIX
  2. nix shell nixpkgs#sops -c sops updatekeys secrets/hosts/$FLAKE_TARGET.yaml
  3. commit + push
  4. Rebuild this host from the new commit (after first boot, or re-run this
     installer from the updated repo).
If the password stored in the yaml is unknown, rotate it while at it:
  nix shell nixpkgs#sops -c sops secrets/hosts/$FLAKE_TARGET.yaml   # dk_password_hash
  nix shell nixpkgs#whois --command mkpasswd -m yescrypt
FIX
  fi
fi

# --- Summary ---

echo ""
echo "=============================="
echo "       INSTALL SUCCESS        "
echo "=============================="
echo "Host:   $FLAKE_TARGET"
echo "Commit: $PINNED_COMMIT"
[[ $HAS_DISKO -eq 1 ]] && echo "Disko:  $DISKO_REV"
if [[ $HAS_SOPS -eq 1 ]]; then
  if [[ $FIRST_BOOT_CREDENTIALS_OK -eq 1 ]]; then
    echo "sops:   identity OK"
  else
    echo "sops:   ATTENTION REQUIRED (see warning above)"
  fi
fi
echo ""

# --- Post-boot instructions (host-aware) ---

if [[ $HAS_SECUREBOOT -eq 1 ]]; then
  echo "POST-BOOT: Set up Secure Boot once running:"
  echo "  1. UEFI firmware -> Secure Boot setup mode (skip 1-2 if these keys are already enrolled;"
  echo "     if the firmware holds OTHER keys, reset Secure Boot to defaults there first)"
  echo "  2. sudo sbctl enroll-keys --microsoft"
  echo "  3. Reboot -> UEFI firmware -> enable Secure Boot"
else
  echo "POST-BOOT: Review and rebuild as needed:"
  echo "  sudo nixos-rebuild switch --flake .#$FLAKE_TARGET"
fi

if [[ $FIRST_BOOT_CREDENTIALS_OK -eq 0 ]]; then
  echo ""
  echo "NOTE: Do not rely on sudo after first boot until the sops fix above is done."
fi

confirm "Reboot now?"
reboot
