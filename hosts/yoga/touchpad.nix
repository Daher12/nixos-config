{
  config,
  lib,
  mainUser,
  pkgs,
  ...
}:

let
  cfg = config.features.touchpad-reset;

  # ELAN06FA:00 04F3:3202 touchpad episode tool. Hardware facts
  # (sysfs-verified 2026-11-28 and 2026-12-04): i2c-hid device ALONE on
  # controller AMDI0010:00 (bus i2c-0), pad IRQ line named ELAN06FA:00
  # (amd_gpio), "Touchpad" evdev node whose number shifts across boots.
  # Episode signature seen 2026-12-04: libinput touch-jump discards
  # (sluggish cursor), then ≥84 s with no input reaching the session
  # (Noctalia's idle timer as the witness), then silent self-recovery
  # with no kernel trace; since 2026-11-30 occasionally preceded by
  # i2c_designware lost-arbitration/spurious-STOP lines. Cause still
  # open: device/firmware silence vs stuck compositor/slot state — this
  # tool's evdev record is what splits the two.
  #
  # `yoga-touchpad-reset` samples the devices DURING an episode and then
  # rebinds the i2c-hid driver as recovery. Invoked root via sudo from the
  # Mod+Shift+T foot window (password typed — no NOPASSWD grant);
  # `--no-reset` captures only. Run it the moment the pad misbehaves —
  # keep moving/tapping/clicking during the 10 s recording — and run it
  # again right after a self-recovery; kernel tail and key state stay
  # informative then. (Raw hidraw was dropped deliberately: hid-tools
  # drags a Python env into the closure for one extra layer the evdev
  # record already answers. The "yoga (MCS)" / "BlueZ 5.86 (MCS)" virtual
  # media-key node is covered by the key-state dump; creator CONFIRMED
  # 2026-12-05: bluetoothd (the node self-reports "BlueZ 5.86 (MCS)" after
  # its latest re-creation — earlier boots named it "yoga (MCS)").)
  #
  # OFF by default: `features.touchpad-reset.enable` in
  # hosts/yoga/default.nix is commented out — uncomment that one line to
  # activate script + packages + the Mod+Shift+T bind (the HM pin at the
  # bottom rides the same switch, desktop-niri.nix:172 precedent). The
  # switch is read by BOTH yoga attrs: yoga-gnome would install the
  # script/packages too; its pin is inert there (home/niri.nix renders
  # only under desktop.niri.enable).
  #
  # sudo wipes PATH (env_reset), so the script pins its own upfront.
  path = lib.makeBinPath [
    pkgs.coreutils
    pkgs.gawk
    pkgs.gnugrep
    pkgs.systemd
    pkgs.libinput.bin
    pkgs.python3Minimal
  ];

  # Paragraph mode over /proc/bus/input/devices (RS="" = one record per
  # device block) — evdev node numbers change every boot, so always
  # resolve by NAME, never hardcode eventN.
  resolveEv = name: ''
    awk -v RS= '/${name}/{if(match($0,/event[0-9]+/))print substr($0,RSTART,RLENGTH); exit}' /proc/bus/input/devices
  '';

  resetScript = pkgs.writeShellScriptBin "yoga-touchpad-reset" ''
        export PATH=${path}:$PATH
        set -u
        umask 027

        only_capture=0
        [ "''${1:-}" = "--no-reset" ] && only_capture=1

        # The capture ROOT must be traversable for the invoking user:
        # umask 027 would create it root:root 0750 (unreadable captures).
        # The per-run directory keeps the umask defaults and is handed
        # over on exit, below.
        install -d -m 0755 "''${TOUCHPAD_CAPTURE_DIR:-/var/log/touchpad}" || exit 1
        out=''${TOUCHPAD_CAPTURE_DIR:-/var/log/touchpad}/$(date +%Y%m%d-%H%M%S)
        mkdir -p "$out" || exit 1
        echo "capture dir: $out"

        touch_ev=$(${resolveEv "ELAN06FA.*Touchpad"})
        kb_ev=$(${resolveEv "AT Translated Set 2 keyboard"})
        # Pad IRQ line resolved BY NAME (the /proc/interrupts line carrying
        # ELAN06FA) — the number itself is never hardcoded.
        irq_line=$(grep -m1 'ELAN06FA' /proc/interrupts | awk -F: '{gsub(/ /, "", $1); print $1}')
        echo "nodes: touch=$touch_ev kb=$kb_ev irq=$irq_line" | tee "$out/nodes.txt"

        # When invoked via sudo, hand the capture to the invoking user so
        # later analysis needs no root. On EXIT, not here: files keep
        # landing until the last line (records, irq-after), and anything
        # created after a chown is root:root again under umask 027.
        if [ -n "''${SUDO_UID:-}" ]; then
          trap 'chown -R "''${SUDO_UID}:''${SUDO_GID:-''${SUDO_UID}}" "$out"' EXIT
        fi

        # Pre-state snapshot: pad IRQ counters, system pressure, full device
        # map, recent kernel lines (i2c faults surface here first).
        if [ -n "$irq_line" ]; then
          grep -E "^ *$irq_line:" /proc/interrupts > "$out/irq-before.txt" 2>/dev/null || true
        fi
        cat /proc/pressure/cpu /proc/pressure/io /proc/pressure/memory > "$out/psi.txt" 2>/dev/null || true
        cp /proc/bus/input/devices "$out/input-devices.txt"
        journalctl -k --since '-10 min' --no-pager | grep -iE 'i2c|elan|hid|input' > "$out/kernel-tail.txt" || true

        echo
        echo ">>> recording in 1s — KEEP USING THE PAD for ~10s: move, tap, click"
        echo
        sleep 1

        # Parallel: AT keyboard record (a stuck key autorepeats here and would
        # hold dwt over the pad — the down-without-up pattern shows even with
        # libinput's DEFAULT keycode obfuscation, which stays on deliberately:
        # typed passwords land in a persisted file otherwise; WHICH key is
        # held comes from the EVIOCGKEY dump below) and the key-state dump of
        # every device (covers the "yoga (MCS)" virtual media-key node too).
        if [ -n "$kb_ev" ]; then
          timeout 10 libinput record "/dev/input/$kb_ev" > "$out/record-keyboard.yaml" 2>&1 &
        fi
        python3 - <<'PYEOF' > "$out/key-state.txt" 2>&1 &
    import os, re, fcntl, array
    req = (2 << 30) | (96 << 16) | (0x45 << 8) | 0x18  # EVIOCGKEY(96) = 0x80604518
    for block in open('/proc/bus/input/devices').read().split('\n\n'):
        n = [l for l in block.splitlines() if l.startswith('N:')]
        h = [l for l in block.splitlines() if l.startswith('H:')]
        if not n or not h:
            continue
        m = re.search(r'event\d+', h[0])
        if not m:
            continue
        dev = '/dev/input/' + m.group(0)
        try:
            fd = os.open(dev, os.O_RDONLY | os.O_NONBLOCK)
            buf = array.array('B', bytes(96))
            got = fcntl.ioctl(fd, req, buf)
            os.close(fd)
        except OSError as e:
            print(dev, n[0], 'SKIP', e)
            continue
        if got != 96:
            # Never report a truncated dump as clean — a silent short read
            # hides every key bit beyond the copy length (QC 2026-12-04: a
            # wrong size field read only bits 0-95 and passed vacuously).
            print(dev, n[0], 'TRUNCATED', got)
            continue
        held = [i for i in range(96 * 8) if buf[i >> 3] & (1 << (i & 7))]
        print(dev, n[0], 'HELD: ' + (','.join(map(str, held)) if held else 'none'))
    PYEOF
        # Foreground 10 s evdev record of the pad (compositor-agnostic truth:
        # does the device emit frames at all, and what do they look like).
    if [ -n "$touch_ev" ]; then
      timeout 10 libinput record "/dev/input/$touch_ev" > "$out/record-touchpad.yaml" 2>&1
        else
          echo "touchpad evdev node NOT FOUND while capturing" | tee -a "$out/nodes.txt"
        fi
        wait

    if [ "$only_capture" -eq 1 ]; then
      if [ -n "$irq_line" ]; then
        grep -E "^ *$irq_line:" /proc/interrupts > "$out/irq-after.txt" 2>/dev/null || true
      fi
      echo "capture-only done: $out"
      exit 0
    fi

        # --- Recovery: unbind/bind the i2c-hid driver (pointer blinks ~2s) --
        drv=/sys/bus/i2c/drivers/i2c_hid_acpi
        pad=i2c-ELAN06FA:00
        echo "--- rebinding $pad ---"
        if [ -d "$drv/$pad" ]; then
          echo "$pad" > "$drv/unbind"
          sleep 1
        fi
        echo "$pad" > "$drv/bind"
        sleep 2
        touch_new=$(${resolveEv "ELAN06FA.*Touchpad"})
        echo "after rebind: touch=$touch_new" | tee -a "$out/nodes.txt"
        if [ -n "$touch_new" ]; then
          echo "PAD REBOUND OK — cursor should work again"
        else
          echo "PAD DID NOT COME BACK — see $out/kernel-tail.txt; fallback: suspend/resume or reboot"
        fi
    if [ -n "$irq_line" ]; then
      grep -E "^ *$irq_line:" /proc/interrupts > "$out/irq-after.txt" 2>/dev/null || true
    fi
    echo "done: $out"
  '';
in
{
  options.features.touchpad-reset = {
    enable = lib.mkEnableOption ''
      the ELAN06FA touchpad episode tool: the yoga-touchpad-reset script
      (episode capture + i2c-hid driver rebind recovery), the evtest and
      libinput diagnostic packages, and the Mod+Shift+T bind (this switch
      also pins home/niri.nix' desktop.niri.touchpadResetCommand, so one
      line activates everything)
    '';
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [
      resetScript
      # Ad-hoc diagnosis (not installed otherwise): evtest for one-shot
      # queries, libinput tools for manual record/debug-events.
      pkgs.evtest
      pkgs.libinput.bin
    ];

    # The Mod+Shift+T bind rides this same switch: the pin is only set
    # while enabled, and home/niri.nix renders the bind only for a set pin.
    home-manager.users.${mainUser}.desktop.niri.touchpadResetCommand = "yoga-touchpad-reset";
  };
}
