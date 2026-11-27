# Sunshine game-stream host (Moonlight), run manually (no NixOS service).
#
# Start from a terminal inside Hyprland: `sunshine` (Ctrl-C to stop), or detached:
# `setsid -f sunshine >/dev/null 2>&1`. Web UI (pairing PIN): https://localhost:47990
#
# Config is NOT managed by Nix: ~/.config/sunshine/sunshine.conf and apps.json, editable by
# hand or via the web UI. Pairing credentials/state also live in ~/.config/sunshine/.
# The Desktop/Steam apps run ~/.scripts/sunshine.sh start|stop (from ~/dotfiles) as prep-cmd
# to create/remove the Hyprland headless output `REMOTE`, captured via wlr-screencopy
# (no CAP_SYS_ADMIN needed).
#
# This module only provides what a manual run needs from the system (the parts of
# services.sunshine minus the user service and generated config).
{pkgs, ...}: {
  environment.systemPackages = [pkgs.sunshine];

  # Virtual keyboard/mouse/gamepads for Moonlight input.
  boot.kernelModules = ["uinput"];
  services.udev.packages = [pkgs.sunshine];

  # LAN + Tailscale. Base port 47989 (Sunshine default).
  networking.firewall = {
    allowedTCPPorts = [47984 47989 47990 48010];
    allowedUDPPorts = [47998 47999 48000 48002 48010];
  };

  # Moonlight host discovery (Sunshine publishes itself via Avahi).
  services.avahi = {
    enable = true;
    settings.publish = {
      disable-publishing = false;
      disable-user-service-publishing = false;
      publish-addresses = true;
    };
  };
}
