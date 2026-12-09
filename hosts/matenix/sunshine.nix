# Sunshine game-stream host (Moonlight), auto-started in Hyprland via systemd user service.
#
# Manage with `systemctl --user status|restart|stop sunshine`.
# Web UI (pairing PIN): https://localhost:47990
#
# Config is NOT managed by Nix: ~/.config/sunshine/sunshine.conf and apps.json, editable by
# hand or via the web UI. Pairing credentials/state also live in ~/.config/sunshine/.
# Uses VA-API hardware encoding on the AMD RX 6600 (/dev/dri/renderD128) and wlr-screencopy
# on the Hyprland headless REMOTE output created by ~/.scripts/sunshine.sh.
{pkgs, ...}: {
  environment.systemPackages = [pkgs.sunshine];

  # Virtual keyboard/mouse/gamepads for Moonlight input.
  boot.kernelModules = ["uinput"];
  services.udev.packages = [pkgs.sunshine];

  # Start automatically inside Hyprland (including after unattended boot auto-login)
  # while keeping ~/.config/sunshine/{sunshine.conf,apps.json} mutable.
  systemd.user.services.sunshine = {
    description = "Sunshine self-hosted game stream host";
    wantedBy = ["graphical-session.target"];
    after = ["graphical-session.target" "pipewire.service" "pipewire-pulse.service"];
    partOf = ["graphical-session.target"];
    path = ["/etc/profiles/per-user/mate" "/run/current-system/sw"];
    unitConfig.ConditionEnvironment = "XDG_CURRENT_DESKTOP=Hyprland";
    serviceConfig = {
      ExecStart = "${pkgs.sunshine}/bin/sunshine";
      Restart = "on-failure";
      RestartSec = 5;
    };
  };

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
