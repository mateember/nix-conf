{pkgs, ...}: {
  imports = [
    # Include the results of the hardware scan.
    ./hardware-configuration.nix
    ../../modules/common.nix
    ./services.nix
    ./smart-home.nix
    ./csumpi-backup.nix
    ./alerts.nix
  ];

  nix.gc.options = "--delete-older-than 14d";

  # ---- Bootloader, Kernel & Power -------------------------------------------
  boot = {
    initrd.systemd.tpm2.enable = false;
    kernelParams = ["amd_pstate=active"];
    kernel.sysctl = {
      "vm.page-cluster" = 0;
      "vm.swappiness" = 100;
    };
    loader = {
      efi.efiSysMountPoint = "/boot";
      grub = {
        efiSupport = true;
        useOSProber = false;
        device = "nodev";
      };
    };
  };

  powerManagement.cpuFreqGovernor = "powersave";

  # ---- Networking & Firewall ------------------------------------------------
  networking = {
    hostName = "homelab";
    networkmanager.enable = true;

    firewall = {
      enable = true;
      allowPing = true;
      trustedInterfaces = [];
      allowedTCPPorts = [443 631 26000 16000 10809 3260 12049 10445];
      allowedUDPPorts = [67 68 69 4011];
      allowedTCPPortRanges = [];
      allowedUDPPortRanges = [];
      interfaces.tailscale0.allowedTCPPorts = [61208];
    };
  };

  # ---- Locale & Console -----------------------------------------------------
  i18n.extraLocaleSettings = {
    LC_ADDRESS = "hu_HU.UTF-8";
    LC_IDENTIFICATION = "hu_HU.UTF-8";
    LC_MEASUREMENT = "hu_HU.UTF-8";
    LC_MONETARY = "hu_HU.UTF-8";
    LC_NAME = "hu_HU.UTF-8";
    LC_NUMERIC = "hu_HU.UTF-8";
    LC_PAPER = "hu_HU.UTF-8";
    LC_TELEPHONE = "hu_HU.UTF-8";
    LC_TIME = "hu_HU.UTF-8";
  };

  services.xserver.xkb.variant = "";
  console.keyMap = "hu";

  # ---- Users ----------------------------------------------------------------
  users = {
    groups.www-data.gid = 33;
    users.mate = {
      description = "Máté Tamás Kiss";
      extraGroups = ["networkmanager" "wheel" "docker" "www-data"];
      shell = pkgs.fish;
      linger = true;
      packages = [];
    };
  };

  security.tpm2.enable = false;

  # ---- Programs & Packages --------------------------------------------------
  programs.direnv = {
    enable = true;
    nix-direnv.enable = true;
  };

  environment.systemPackages = with pkgs; [
    neovim
    fish
    fastfetch
    speedtest-cli
    zellij
    tmux
    bat
    gh
    trash-cli
    wirelesstools
    glances
    ddclient
    iw
    steamcmd
    distrobox
  ];

  # ---- Systemd Units, Services & Timers -------------------------------------
  systemd.units."dev-tpmrm0.device".enable = false;
  systemd = {
    tpm2.enable = false;

    services = {
      "glances-manual" = {
        description = "Glances web monitor";
        enable = true;
        after = ["network.target"];
        wantedBy = ["multi-user.target"];
        serviceConfig = {
          Type = "simple";
          User = "mate";
          ExecStart = "${pkgs.glances}/bin/glances --port 61208 --webserver --time 5 --disable-plugin gpu";
          Restart = "on-failure";
          RestartSec = "10s";
        };
      };

      "rclone-sync" = {
        enable = true;
        description = "rclone Sync Gdrive to Onedrive";
        after = ["network-online.target"];
        wants = ["network-online.target"];
        onFailure = ["notify-failure@%n.service"];
        serviceConfig = {
          Type = "oneshot";
          User = "mate";
          Environment = ["HOME=/home/mate"];
          ExecStart = "${pkgs.rclone}/bin/rclone sync GDrive101:/onyx BMEOffice:/onyx -v";
        };
      };

      "dynadotdns" = {
        enable = true;
        description = "Update Dynadot DDNS for hl.kmate.org";
        after = ["network-online.target"];
        wants = ["network-online.target"];
        onFailure = ["notify-failure@%n.service"];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "/home/mate/randomfiles/ddclient/update.sh";
        };
      };

      "dynadotcert" = {
        description = "Update Dynadot SSL certificate";
        after = ["network-online.target"];
        wants = ["network-online.target"];
        onFailure = ["notify-failure@%n.service"];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${pkgs.bash}/bin/bash /home/mate/randomfiles/scripts/certcurl.sh";
          ExecStartPost = "${pkgs.systemd}/bin/systemctl try-reload-or-restart nginx.service";
        };
      };

      "set_fb_blank_1" = {
        description = "Set framebuffer blank state to 1";
        enable = true;
        after = ["multi-user.target"];
        script = "echo 1 > /sys/class/graphics/fb0/blank";
        wantedBy = ["multi-user.target"];
      };

      "battery-charge-limit" = {
        description = "Cap laptop battery charge at 60% for 24/7 AC operation";
        wantedBy = ["multi-user.target"];
        serviceConfig.Type = "oneshot";
        script = ''
          set -euo pipefail
          applied=0
          for f in /sys/class/power_supply/BAT*/charge_control_end_threshold; do
            if [ -w "$f" ]; then
              echo 60 > "$f"
              echo "battery-charge-limit: set $f to 60"
              applied=1
            fi
          done
          if [ "$applied" -eq 0 ]; then
            for f in /sys/bus/platform/drivers/ideapad_acpi/*/conservation_mode; do
              if [ -w "$f" ]; then
                echo 1 > "$f"
                echo "battery-charge-limit: enabled $f"
                applied=1
              fi
            done
          fi
          if [ "$applied" -eq 0 ]; then
            echo "battery-charge-limit: no supported battery threshold sysfs node found"
          fi
        '';
      };
    };

    timers = {
      "rclone-sync" = {
        description = "Daily rclone sync GDrive to OneDrive";
        wantedBy = ["timers.target"];
        timerConfig = {
          OnCalendar = "daily";
          Persistent = true;
        };
      };
      "dynadotdns" = {
        description = "Run Dynadot DDNS updater every 5 minutes";
        wantedBy = ["timers.target"];
        timerConfig = {
          OnBootSec = "1min";
          OnUnitActiveSec = "5min";
          Persistent = true;
        };
      };
      "dynadotcert" = {
        description = "Monthly Dynadot SSL certificate update";
        wantedBy = ["timers.target"];
        timerConfig = {
          OnCalendar = "monthly";
          Persistent = true;
        };
      };
    };
  };

  system.stateVersion = "24.11"; # Did you read the comment?
}
