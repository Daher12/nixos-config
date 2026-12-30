{ lib, ... }:

{
  features = {
    desktop-niri.enable = lib.mkDefault true;
    fonts.enable = lib.mkDefault true;
  };
}
