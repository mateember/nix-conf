# Sunshine game-stream host (Moonlight) with a per-session virtual monitor.
#
# Start/stop manually (no autostart): `systemctl --user start sunshine` / `stop sunshine`.
# Web UI (pairing PIN): https://localhost:47990
#
# Each Moonlight session runs ~/.scripts/sunshine.sh (from ~/dotfiles/scripts) as prep-cmd:
# it creates a Hyprland headless output `REMOTE` at the client's resolution/FPS and
# removes it again on quit. Sunshine captures `REMOTE` via wlr-screencopy, which (unlike
# KMS) can see headless outputs, so no CAP_SYS_ADMIN wrapper is needed.
# Pairing credentials/state stay in ~/.config/sunshine/.
_: let
  prep = {
    do = "/home/mate/.scripts/sunshine.sh start";
    undo = "/home/mate/.scripts/sunshine.sh stop";
  };
in {
  services.sunshine = {
    enable = true;
    autoStart = false;
    capSysAdmin = false;
    openFirewall = true; # TCP 47984/47989/47990/48010, UDP 47998-48000/48002/48010 (LAN + Tailscale)

    settings = {
      sunshine_name = "matevono";
      capture = "wlr";
      output_name = "REMOTE"; # matched by Wayland output name
      encoder = "vaapi";
      adapter_name = "/dev/dri/renderD128";
      fec_percentage = 20;
    };

    applications = {
      env.PATH = "$(PATH):$(HOME)/.local/bin:/run/current-system/sw/bin:/etc/profiles/per-user/mate/bin";
      apps = [
        {
          name = "Desktop";
          image-path = "desktop.png";
          prep-cmd = [prep];
          auto-detach = "true";
          wait-all = "true";
          exit-timeout = "5";
        }
        {
          name = "Steam Big Picture";
          image-path = "steam.png";
          prep-cmd = [prep];
          detached = ["setsid steam steam://open/bigpicture"];
        }
      ];
    };
  };
}
