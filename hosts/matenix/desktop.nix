# Desktop environments (Hyprland + Quickshell shell, COSMIC),
# audio (PipeWire), fonts, portals, and PAM/KWallet.
#
# Hyprland desktop with the Quickshell shell (COSMIC theme):
# The dotfiles (~/dotfiles/config/hypr, ~/dotfiles/config/quickshell) hold the configs;
# this module provides the session, PAM/portal/hardware bits and every runtime dependency.
{
  config,
  lib,
  pkgs,
  ...
}: let
  # Calendar events for the shell's calendar popup (Quickshell, config/quickshell/modules/Clock.qml).
  pythonCalendar = pkgs.python3.withPackages (p: [p.pygobject3]);
  typelibs = with pkgs; [
    evolution-data-server # EDataServer, ECal, Camel
    libical # ICalGLib
    glib # GLib, GObject, Gio
    gobject-introspection # libxml2 typelib
    libsoup_3
    json-glib
  ];
  hcs-calendar-events = pkgs.writeShellScriptBin "hcs-calendar-events" ''
    export GI_TYPELIB_PATH=${lib.makeSearchPath "lib/girepository-1.0" typelibs}''${GI_TYPELIB_PATH:+:$GI_TYPELIB_PATH}
    exec ${pythonCalendar}/bin/python3 "''${HCS_CALENDAR_SCRIPT:-$HOME/.config/quickshell/scripts/calendar-events.py}" "$@"
  '';

  # Boot auto-login wrapper: marks this session for immediate locking once Hyprland is up,
  # then hands off to UWSM with the same command as hyprland-uwsm.desktop.
  autologinHyprland = pkgs.writeShellScript "matenix-autologin-hyprland" ''
    [ -r /etc/profile ] && . /etc/profile
    runtime_dir="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    mkdir -p "$runtime_dir"
    touch "$runtime_dir/hcs-autologin-lock"
    exec ${pkgs.uwsm}/bin/uwsm start -e -D Hyprland hyprland.desktop
  '';

  autologinLock = pkgs.writeShellScript "matenix-autologin-lock" ''
    runtime_dir="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    rm -f "$runtime_dir/hcs-autologin-lock"
    exec /home/mate/.config/hypr/scripts/lock.sh lock
  '';

  # Desktop hypridle config: lock + turn displays off on idle, never auto-suspend
  # (explicit suspend still locks via before_sleep_cmd and wakes cleanly via after_sleep_cmd).
  hypridleDesktopConf = pkgs.writeText "hypridle-matenix.conf" ''
    general {
        inhibit_sleep = 3
        lock_cmd = ~/.config/hypr/scripts/lock.sh
        before_sleep_cmd = ~/.config/hypr/scripts/lock.sh sleep; playerctl pause-all
        after_sleep_cmd = ~/.config/hypr/scripts/lock.sh wake; ~/.config/hypr/scripts/wake-panel.sh
    }

    listener {
        timeout = 245
        on-timeout = loginctl lock-session
    }

    listener {
        timeout = 250
        on-timeout = hyprctl dispatch 'hl.dsp.dpms({ action = "disable" })'
        on-resume = hyprctl dispatch 'hl.dsp.dpms({ action = "enable" })'; ~/.config/hypr/scripts/reassert-cursor.sh
    }
  '';
in {
  # ---- Sessions -------------------------------------------------------------
  # UWSM-managed session ("Hyprland (UWSM)" in cosmic-greeter). UWSM starts
  # graphical-session.target, which xdg-desktop-portal needs (screen sharing, file pickers).
  # Hyprland reads ~/.config/hypr/hyprland.lua.
  programs = {
    hyprland = {
      enable = true;
      withUWSM = true;
      xwayland.enable = true;
      package = pkgs.hyprland;
      portalPackage = pkgs.xdg-desktop-portal-hyprland;
    };

    niri = {
      package = pkgs.niri;
      enable = false;
      useNautilus = true;
    };
  };

  # ---- Display Manager, Desktops & PipeWire ---------------------------------
  services = {
    gnome = {
      evolution-data-server.enable = true;
      gnome-online-accounts.enable = true;
      glib-networking.enable = true;
      sushi.enable = true;
      gnome-keyring.enable = lib.mkForce false;
      gnome-browser-connector.enable = false;
      gnome-remote-desktop.enable = false;
    };

    flatpak.enable = true;

    pipewire = {
      enable = true;
      alsa.enable = true;
      alsa.support32Bit = true;
      pulse.enable = true;
    };

    xserver.enable = false;
    desktopManager.plasma6.enable = false;
    desktopManager.gnome.enable = false;
    desktopManager.cosmic.enable = true;
    displayManager = {
      gdm.enable = false;
      cosmic-greeter.enable = true;
      autoLogin = {
        enable = false;
        user = "mate";
      };
    };

    # Auto-login into Hyprland (UWSM) on boot so Sunshine is reachable after unattended reboots,
    # immediately locked by hcs-autologin-lock.service; logging out falls back to cosmic-greeter.
    greetd.settings.initial_session = {
      user = "mate";
      command = "${autologinHyprland}";
    };

    getty.autologinUser = null;
    gvfs.enable = true;
    tumbler.enable = true;
  };

  # ---- Lock Screen, Polkit & KWallet PAM ------------------------------------
  security.pam.services = {
    qs-lock = {};
    hyprlock = {};
    swaylock = {};

    # cosmic-greeter is implemented via greetd
    greetd.enableKwallet = true;
    # Fallbacks depending on cosmic-greeter's direct PAM service
    gdm.enableKwallet = true;
    gdm.kwallet.forceRun = true;
    cosmic-greeter.enableKwallet = true;
    cosmic-greeter.kwallet.forceRun = true;
    login.enableKwallet = true;
    login.kwallet.enable = true;
    cosmic-greeter.enableGnomeKeyring = true;
  };

  # The shell is the polkit agent in Hyprland. Keep polkit-gnome
  # (started with graphical-session.target) for the other desktops only.
  systemd.user.services = {
    "app-ibus-daemon@autostart" = {
      enable = false;
      unitConfig.ConditionPathExists = "/var/empty";
    };

    polkit-gnome-authentication-agent-1 = {
      description = "polkit-gnome-authentication-agent-1";
      wantedBy = ["graphical-session.target"];
      wants = ["graphical-session.target"];
      after = ["graphical-session.target"];
      unitConfig.ConditionEnvironment = "!XDG_CURRENT_DESKTOP=Hyprland";
      serviceConfig = {
        Type = "simple";
        ExecStart = "${pkgs.polkit_gnome}/libexec/polkit-gnome-authentication-agent-1";
        Restart = "on-failure";
        RestartSec = 1;
        TimeoutStopSec = 10;
      };
    };

    # PAM (cosmic-greeter/greetd) stores the login password; pam_kwallet_init must run inside the
    # session to hand it to kwalletd. Its autostart entry has X-systemd-skip=true, so UWSM never
    # starts it: run it as a user service for Hyprland sessions instead.
    hyprland-kwallet-unlock = {
      description = "Unlock KWallet with the login password (Hyprland)";
      wantedBy = ["graphical-session.target"];
      after = ["graphical-session.target"];
      partOf = ["graphical-session.target"];
      unitConfig.ConditionEnvironment = "XDG_CURRENT_DESKTOP=Hyprland";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.kdePackages.kwallet-pam}/libexec/pam_kwallet_init";
      };
    };

    hcs-autologin-lock = {
      description = "Lock Hyprland immediately after boot auto-login";
      wantedBy = ["graphical-session.target"];
      after = ["wayland-session-waitenv.service"];
      path = ["/etc/profiles/per-user/mate" "/run/current-system/sw"];
      unitConfig = {
        ConditionEnvironment = "XDG_CURRENT_DESKTOP=Hyprland";
        ConditionPathExists = "%t/hcs-autologin-lock";
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${autologinLock}";
      };
    };

    hypridle = {
      path = ["/etc/profiles/per-user/mate" "/run/current-system/sw"];
      unitConfig.ConditionEnvironment = "XDG_CURRENT_DESKTOP=Hyprland";
      serviceConfig.ExecStart = ["" "${config.services.hypridle.package}/bin/hypridle -c ${hypridleDesktopConf}"];
    };

    # Forward Bluetooth AVRCP media controls (AirPods stem double/triple-press track skipping) to MPRIS.
    mpris-proxy = {
      description = "Bluetooth mpris proxy";
      wantedBy = ["graphical-session.target"];
      wants = ["dbus.socket"];
      after = ["dbus.socket" "dbus.service"];
      serviceConfig = {
        Type = "simple";
        ExecStart = "${config.hardware.bluetooth.package}/bin/mpris-proxy";
        Restart = "on-failure";
        RestartSec = 5;
      };
    };
  };

  # XDG autostart: UWSM runs XDG autostart entries in Hyprland. Hide the ones the shell replaces
  # (user entries in ~/.config/autostart override the system ones by file name):
  # polkit-gnome would take the polkit agent slot in Hyprland; nm-applet is disabled everywhere.
  home-manager.users.mate.xdg.configFile = {
    "autostart/nm-applet.desktop".text = ''
      [Desktop Entry]
      Type=Application
      Name=NetworkManager Applet
      Hidden=true
    '';

    "autostart/polkit-gnome-authentication-agent-1.desktop".text = ''
      [Desktop Entry]
      Type=Application
      Name=PolicyKit Authentication Agent
      Exec=${pkgs.polkit_gnome}/libexec/polkit-gnome-authentication-agent-1
      NoDisplay=true
      NotShowIn=Hyprland;
      AutostartCondition=GNOME3 unless-session gnome
    '';
  };

  # ---- Portals --------------------------------------------------------------
  # Hyprland portal for screen sharing, COSMIC's file chooser, KWallet for secrets (Flatpak apps).
  # Note: ~/.config/xdg-desktop-portal/hyprland-portals.conf overrides this file if it exists.
  xdg = {
    menus.enable = true;
    portal = {
      xdgOpenUsePortal = true;
      enable = true;
      extraPortals = [pkgs.kdePackages.xdg-desktop-portal-kde pkgs.xdg-desktop-portal-gtk];
      config.hyprland = {
        default = ["hyprland" "gtk"];
        "org.freedesktop.impl.portal.FileChooser" = ["cosmic"];
        "org.freedesktop.impl.portal.Secret" = ["kwallet"];
      };
    };
  };

  # ---- Environment Variables ------------------------------------------------
  environment = {
    sessionVariables = {
      NIXOS_OZONE_WL = "1";
      COSMIC_DATA_CONTROL_ENABLED = "1";
      AMD_VULKAN_ICD = "RADV";
      # Emoji list for the launcher's emoji picker (":" mode, SUPER period).
      HCS_EMOJI_FILE = "${pkgs.unicode-emoji}/share/unicode/emoji/emoji-test.txt";
      # Desktop hypridle config path so Quickshell Settings displays the active (no-sleep) schedule.
      HYPRIDLE_CONFIG = "${hypridleDesktopConf}";
    };
    variables = {
      QT_QPA_PLATFORMTHEME = lib.mkForce "qt6ct";
      EDITOR = "nvim";
    };
    gnome.excludePackages = with pkgs; [
      gnome-tour
      gnome-console
      gnome-connections
      epiphany # web browser
      geary # email reader
      evince # document viewer
    ];
  };

  # ---- Fonts ----------------------------------------------------------------
  fonts = {
    fontDir.enable = true;
    packages = with pkgs; [
      nerd-fonts.jetbrains-mono
      corefonts
      nerd-fonts.fira-code
      cantarell-fonts
      roboto
      liberation_ttf
      openmoji-color
      material-symbols # shell icons
      fira-sans # shell UI font
      noto-fonts-color-emoji # emoji picker
    ];

    fontconfig = {
      hinting.autohint = true;
      defaultFonts = {
        emoji = ["OpenMoji Color"];
      };
    };
  };

  # ---- Shell Runtime Dependencies -------------------------------------------
  # Patch hypridle 0.1.8 with upstream PR #215 so transient idle inhibitors
  # (e.g. fwupd-refresh / udisksd) don't recreate already-idled listeners and
  # drop their pending on-resume (DPMS wake) event.
  services.hypridle = {
    enable = true;
    package = pkgs.hypridle.overrideAttrs (old: {
      patches =
        (old.patches or [])
        ++ lib.optionals (lib.versionOlder old.version "0.1.9") [
          (pkgs.fetchpatch {
            name = "hypridle-only-rearm-inhibited-listeners.patch";
            url = "https://github.com/hyprwm/hypridle/commit/3b6ad31af62185a3565e39f55969b4fa73853ead.patch";
            hash = "sha256-rRklX2dkRctKoqMFIf5PYq6/wL+nBopHpOaVPbM/BL8=";
          })
        ];
    });
  };

  # quickshell itself is in home.nix.
  environment.systemPackages =
    [hcs-calendar-events]
    ++ (with pkgs; [
      # Hyprland tools (hypridle comes from services.hypridle)
      hyprsunset
      hyprshot
      hyprpicker # color picker (SUPER SHIFT P)
      grim
      slurp
      swappy
      satty
      wf-recorder
      wl-screenrec
      # used by the shell
      playerctl
      ddcutil
      cliphist
      wl-clipboard
      wtype # emoji picker types into the focused window
      libqalculate # launcher calculator (qalc)
      libnotify
      jq
      curl
      # apps opened from the bar popups
      pavucontrol
      networkmanagerapplet # nm-connection-editor
      gnome-calendar
      kdePackages.kdeconnect-kde # kdeconnect-indicator (tray)
      # icon theme used by the shell (QS_ICON_THEME=Pop, set in hypr/conf/environment.lua)
      pop-icon-theme
    ]);
}
