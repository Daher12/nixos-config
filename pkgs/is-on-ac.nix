# Shared "is the machine on AC power" probe (exit 0 = AC, 1 = battery).
# Deduplicates the is_on_ac() shell function that battery-refresh
# (home/battery-refresh.nix), ryzen-tdp (modules/hardware/ryzen-tdp.nix)
# and the noctalia power-profile hook (home/noctalia.nix) each carried;
# see the AC/Battery trigger comments there.
{
  writeShellApplication,
}:

writeShellApplication {
  name = "is-on-ac";

  text = ''
    for psu in /sys/class/power_supply/*; do
      type_file="$psu/type"
      online_file="$psu/online"

      if [ -f "$type_file" ] && [ -f "$online_file" ]; then
        type=$(<"$type_file")
        online=$(<"$online_file")

        # USB* also matches the kernel's USB_PD / USB_C / USB_DCP / USB_CDP
        # supply types — USB-C chargers do not report a literal "USB".
        # Builtin-only (no cat forks): bash $(<) reads the sysfs files.
        case "$type" in
          Mains | USB*)
            if [[ $online == [12] ]]; then
              exit 0
            fi
            ;;
        esac
      fi
    done
    exit 1
  '';
}
