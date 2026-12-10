# Fleet SSH public keys — the single source for the authorizedKeys
# literals hosts declare (consumed as the `fleetKeys` specialArg, wired in
# lib/mkHost.nix). PUBLIC key material only: never add secret material
# here (secrets go through sops-nix).
#
# Structured by trust domain (user/role), not by machine: hosts authorize
# the whole `users.dk` list, so adding or rotating a key only touches this
# file — no per-host authorizedKeys edits.
{
  users.dk = [
    # The key generated on yoga (key comment shows its origin).
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIE900h7UUGyAcICSsxmX2xqEDcF1PTkonC/r9l3xroES dk@yoga"
  ];
}
