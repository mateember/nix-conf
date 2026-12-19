{
  config,
  lib,
  pkgs,
  ...
}: let
  # Root-owned immutable power-mode helper for ~/dotfiles/scripts/tlpmodes.sh.
  # Replaces unsafe NOPASSWD sudo rules on user-writable scripts and wildcard `tee` paths.
  hcsTlpMode = pkgs.writeShellScriptBin "hcs-tlp-mode" ''
    set -euo pipefail
    case "''${1:-}" in
      low)
        ${pkgs.tlp}/bin/tlp bat >/dev/null
        printf 'low-power\n' > /sys/firmware/acpi/platform_profile
        ;;
      balanced)
        ${pkgs.tlp}/bin/tlp bat >/dev/null
        printf 'balanced\n' > /sys/firmware/acpi/platform_profile
        for epp in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
          [ -f "$epp" ] && printf 'balance_performance\n' > "$epp" || true
        done
        ;;
      performance)
        ${pkgs.tlp}/bin/tlp ac >/dev/null
        printf 'performance\n' > /sys/firmware/acpi/platform_profile
        for gov in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
          [ -f "$gov" ] && printf 'performance\n' > "$gov" || true
        done
        for epp in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
          [ -f "$epp" ] && printf 'performance\n' > "$epp" || true
        done
        ;;
      auto)
        ${pkgs.tlp}/bin/tlp start >/dev/null
        ;;
      *)
        exit 2
        ;;
    esac
  '';

  # Switch Lenovo platform_profile/TLP to max performance and scx_lavd to Gaming
  # (--performance --pinned-slice-us 500) whenever GameMode starts, and restore
  # automatic laptop power management when the game closes.
  gamemodeStart = pkgs.writeShellScript "matevono-gamemode-start" ''
    /run/wrappers/bin/sudo -n ${hcsTlpMode}/bin/hcs-tlp-mode performance >/dev/null 2>&1 || true
    ${pkgs.scx-loader}/bin/scxctl switch --mode gaming >/dev/null 2>&1 || true
    ${pkgs.libnotify}/bin/notify-send -a GameMode "GameMode active" "Max performance enabled (Performance profile, CPU, scx_lavd)" >/dev/null 2>&1 || true
  '';

  gamemodeEnd = pkgs.writeShellScript "matevono-gamemode-end" ''
    ${pkgs.scx-loader}/bin/scxctl switch --mode auto >/dev/null 2>&1 || true
    /run/wrappers/bin/sudo -n ${hcsTlpMode}/bin/hcs-tlp-mode auto >/dev/null 2>&1 || true
    ${pkgs.libnotify}/bin/notify-send -a GameMode "GameMode ended" "Restored automatic TLP & scx_lavd profile" >/dev/null 2>&1 || true
  '';

  # WebHID / WebUSB access for ATK Hub (https://hub.atk.pro) with ATK / VXE peripherals
  # (e.g. VXE R1 NearLink, VID 373b). Installed at priority 70 so systemd's
  # 73-seat-late.rules processes TAG+="uaccess" (services.udev.extraRules runs at 99).
  atkHubUdevRules = pkgs.writeTextFile {
    name = "atk-hub-udev-rules";
    destination = "/etc/udev/rules.d/70-atk-hub.rules";
    text = ''
      ACTION=="remove", GOTO="atk_hub_end"

      # ATK / VXE NearLink wired & wireless receivers (VID 373b)
      KERNEL=="hidraw*", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="373b", MODE="0660", TAG+="uaccess"
      SUBSYSTEM=="hidraw", KERNELS=="000[35]:373B:*", MODE="0660", TAG+="uaccess"
      SUBSYSTEM=="usb", ATTR{idVendor}=="373b", ENV{DEVTYPE}=="usb_device", MODE="0660", TAG+="uaccess"

      # Compx / VXE / VGN wired & 2.4G receivers (VID 3554)
      KERNEL=="hidraw*", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="3554", MODE="0660", TAG+="uaccess"
      SUBSYSTEM=="hidraw", KERNELS=="000[35]:3554:*", MODE="0660", TAG+="uaccess"
      SUBSYSTEM=="usb", ATTR{idVendor}=="3554", ENV{DEVTYPE}=="usb_device", MODE="0660", TAG+="uaccess"

      LABEL="atk_hub_end"
    '';
  };

  # Full unit replacements for upstream systemd units whose After=/Before= dependencies
  # cannot be cleared with empty drop-in assignments (`After=` / `Before=` in overrides.conf).
  bootOptSystemdUnits = pkgs.runCommand "matevono-boot-opt-units" {} ''
    mkdir -p "$out/lib/systemd/system"

    # Do not block login (greetd) on network.target; NetworkManager/nftables start in parallel.
    cat > "$out/lib/systemd/system/systemd-user-sessions.service" <<'EOF'
    [Unit]
    Description=Permit User Sessions
    Documentation=man:systemd-user-sessions.service(8)
    After=remote-fs.target nss-user-lookup.target home.mount

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=${config.systemd.package}/lib/systemd/systemd-user-sessions start
    ExecStop=${config.systemd.package}/lib/systemd/systemd-user-sessions stop
    X-RestartIfChanged=false
    EOF

    # Register binfmt_misc (AppImage) during multi-user.target instead of blocking sysinit.target.
    cat > "$out/lib/systemd/system/systemd-binfmt.service" <<'EOF'
    [Unit]
    Description=Set Up Additional Binary Formats
    Documentation=man:systemd-binfmt.service(8) man:binfmt.d(5)
    DefaultDependencies=no
    Conflicts=shutdown.target
    After=proc-sys-fs-binfmt_misc.automount proc-sys-fs-binfmt_misc.mount local-fs.target systemd-tmpfiles-setup.service
    Before=shutdown.target
    ConditionPathIsMountPoint=/proc/sys/fs/binfmt_misc
    ConditionDirectoryNotEmpty=|/lib/binfmt.d
    ConditionDirectoryNotEmpty=|/usr/lib/binfmt.d
    ConditionDirectoryNotEmpty=|/usr/local/lib/binfmt.d
    ConditionDirectoryNotEmpty=|/etc/binfmt.d
    ConditionDirectoryNotEmpty=|/run/binfmt.d
    ${lib.optionalString (config.environment.etc ? "binfmt.d/nixos.conf") "X-Restart-Triggers=${config.environment.etc."binfmt.d/nixos.conf".source}"}

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=${config.systemd.package}/lib/systemd/systemd-binfmt
    ExecStop=${config.systemd.package}/lib/systemd/systemd-binfmt --unregister
    TimeoutSec=90s
    EOF
  '';
in {
  imports = [
    # Include the results of the hardware scan.
    ./hardware-configuration.nix
    ../../modules/common.nix
    ../../modules/eac.nix
    ./desktop.nix
    ./packages.nix
    ./patcher.nix
    ./sunshine.nix
    ./virtualisation.nix
  ];

  # ---- Hardware & Lenovo Yoga 14IMH9 Quirks ---------------------------------
  hardware = {
    bluetooth.enable = true; # enables support for Bluetooth
    bluetooth.powerOnBoot = false;
    bluetooth.settings.General.Experimental = true;
    system76.power-daemon.enable = lib.mkForce false;

    sane = {
      enable = true;
      extraBackends = [pkgs.sane-airscan];
      openFirewall = true;
    };

    xone.enable = true;
    xpadneo.enable = true;

    # External monitor brightness (DDC/CI)
    i2c.enable = true;

    firmware = [
      pkgs.sof-firmware
    ];

    graphics = {
      enable = true;
      package = pkgs.mesa;
      package32 = pkgs.pkgsi686Linux.mesa;

      enable32Bit = true;
      extraPackages = with pkgs; [
        intel-compute-runtime # OpenCL / Level-Zero support for Arc GPU
        libvdpau-va-gl
        vpl-gpu-rt
        intel-media-driver
        level-zero # Low-overhead hardware API
        openvino
      ];
    };
  };

  # ---- Flake & Cachix Settings ----------------------------------------------
  nix.settings = {
    substituters = [
      "https://cosmic.cachix.org/"
      "https://hyprland.cachix.org"
    ];
    trusted-substituters = [
      "https://hyprland.cachix.org"
    ];
    trusted-public-keys = [
      "cosmic.cachix.org-1:Dya9IyXD4xdBehWjrkPv6rtxpmMdRel02smYzA85dPE="
      "hyprland.cachix.org-1:a7pgxzMz7+chwVL3/pzj6jIBMioiJM7ypFP8PwtkuGc="
    ];
    download-buffer-size = 1024288000;
  };

  # ---- Boot & Kernel --------------------------------------------------------
  boot = {
    binfmt.emulatedSystems = ["aarch64-linux"];
    kernelPackages = pkgs.linuxPackages_latest;
    extraModulePackages = with config.boot.kernelPackages; [xone v4l2loopback xpadneo acpi_call];
    initrd.kernelModules = ["i915"];
    kernelParams = [
      "splash"
      "iommu.passthrough=1"
      # Prevent Intel Meteor Lake split-lock throttling stutters in Proton/Windows games.
      "split_lock_detect=off"
    ];

    kernelModules = ["i2c-dev" "coretemp" "ntsync"];

    kernel.sysctl = {
      # ZRAM & writeback tuning
      "vm.page-cluster" = 0;
      "vm.swappiness" = 100;
      "vm.dirty_background_bytes" = 67108864; # 64 MiB
      "vm.dirty_bytes" = 268435456; # 256 MiB
      # Gaming & low-latency desktop tuning
      "vm.max_map_count" = 2147483642;
      "kernel.nmi_watchdog" = 0;
      "kernel.split_lock_mitigate" = 0;
      "fs.file-max" = 2097152;
    };

    plymouth = {
      enable = true;
      theme = "darth_vader";
      themePackages = with pkgs; [
        # By default we would install all themes
        (adi1090x-plymouth-themes.override {
          selected_themes = ["darth_vader"];
        })
      ];
    };

    loader = {
      timeout = 3;
      efi.efiSysMountPoint = "/boot/"; # ← use the same mount point here.

      limine = {
        enable = true;
        secureBoot.enable = true;
        enableEditor = false;
        maxGenerations = 4;
        extraEntries = ''
          /Windows
          protocol: efi_chainload
          path: boot():///EFI/Microsoft/Boot/bootmgfw.efi
        '';
        style = {
          wallpapers = [./assets/im1.jpeg ./assets/im2.jpeg];
          wallpaperStyle = "stretched";
          interface.resolution = "2880x1800";
          graphicalTerminal = {
            font.scale = "3x3"; # This makes the font readable on 2.8K @ 14"
            margin = 100; # Centers the menu better on high-res screens
            marginGradient = 20;

            # Colors: Nord Palette
            background = "7f2e34CC";
            foreground = "d8dee9";
            palette = "2e3440;bf616a;a3be8c;ebcb8b;81a1c1;b48ead;88c0d0;d8dee9";

            # Bright variants for better contrast
            brightForeground = "eceff4";
            brightBackground = "3b4252";
          };
        };
      };
    };
  };

  # ---- Networking & Firewall ------------------------------------------------
  networking = {
    useDHCP = false;
    hostName = "matevono";
    modemmanager.enable = lib.mkForce false;
    networkmanager = {
      enable = true;
      wifi.backend = "wpa_supplicant";
      plugins = [pkgs.networkmanager-strongswan];
      dns = "systemd-resolved";
    };

    nftables.enable = true;
    firewall = {
      enable = true;
      allowedUDPPorts = [24642];
      allowedTCPPorts = [3389]; # Sunshine ports: sunshine.nix

      allowedUDPPortRanges = [
        {
          from = 1714;
          to = 1764;
        }
      ];
      allowedTCPPortRanges = [
        {
          from = 1714;
          to = 1764;
        }
      ];
      trustedInterfaces = ["virbr0" "vnet3"];
    };
  };

  # ---- Systemd & Sleep Workarounds ------------------------------------------
  systemd = {
    # Replace upstream units whose After=/Before= cannot be cleared via drop-in overrides.
    suppressedSystemUnits = [
      "systemd-user-sessions.service"
      "systemd-binfmt.service"
    ];
    packages = [bootOptSystemdUnits];
    targets.multi-user.wants = [
      "systemd-user-sessions.service"
      "systemd-binfmt.service"
    ];

    services = {
      NetworkManager-wait-online.enable = false;
      # Keep /boot genuinely unmounted at boot (prevents bootctl random-seed from
      # triggering boot.automount + fsck.fat and stalling sysinit.target by ~1s).
      systemd-boot-random-seed.enable = false;
      upower.serviceConfig = {
        ProtectSystem = lib.mkForce "no";
        PrivateTmp = lib.mkForce false;
      };
      # gnome-remote-desktop.wantedBy = ["graphical.target"];
      virtqemud.serviceConfig.TimeoutStopSec = "5s";
      virtnetworkd.serviceConfig.TimeoutStopSec = "5s";

      # Workaround: Sometimes xhci driver will become malfunctional after resuming from hibernate / suspend.
      #             This will cause (almost) all external devices stop working.
      #             A simple reset is enough to bring external devices alive :)
      #
      #             Note: to avoid unnecessary resets, we firstly check if integrated camera is presented
      #                   (Should always be there as it was built into machine!).
      #                   If not, just do the reset.
      workaround-reset-xhci-driver-after-resume-if-needed = {
        script = ''
          result=$(${pkgs.usbutils}/bin/lsusb | ${pkgs.gnugrep}/bin/grep Luxvisions || true)
          if [[ -z $result ]]; then
            ${pkgs.kmod}/bin/rmmod xhci_pci xhci_hcd
            ${pkgs.kmod}/bin/modprobe xhci_pci xhci_hcd
          fi
        '';
        after = [
          "suspend.target"
          "hibernate.target"
          "hybrid-sleep.target"
        ];
        wantedBy = [
          "suspend.target"
          "hibernate.target"
          "hybrid-sleep.target"
        ];
      };
    };

    # Workaround: Lenovo seems write bad acpi power management firmware. Without this config,
    #             suspend (to ram / disk) will simply reboot instead of power off. :(
    sleep.settings = {
      Sleep = {
        HibernateMode = "shutdown";
      };
    };
  };

  # ---- Locale & Console -----------------------------------------------------
  i18n.supportedLocales = [
    "C.UTF-8/UTF-8"
    "en_US.UTF-8/UTF-8"
    "hu_HU.UTF-8/UTF-8"
  ];
  console = {
    font = "Lat2-Terminus16";
    useXkbConfig = true; # use xkb.options in tty.
  };

  # ---- Users ----------------------------------------------------------------
  users = {
    groups.libvirtd.members = ["root"];
    users.mate = {
      extraGroups = [
        "mate"
        "flatpak"
        "disk"
        "dialout"
        "qemu"
        "kvm"
        "libvirtd"
        "fuse"
        "i2c"
        "sshd"
        "users"
        "networkmanager"
        "wheel"
        "audio"
        "video"
        "render"
        "tty"
        "libvirt"
        "docker"
        "podman"
        "plugdev"
        "adbusers"
        "gamemode"
      ];
      shell = pkgs.bash;
    };
  };

  # ---- Gaming & Max-Performance Switching -----------------------------------
  # When a game runs with GameMode (`gamemoderun`, Heroic/Steam, or native libgamemode):
  # - Lenovo Yoga EC platform_profile switches to `performance` (max sustained TDP & fan curve)
  # - Intel Meteor Lake governor & HWP EPP switch to `performance`
  # - scx_lavd switches from `--autopower` Auto mode to `gaming` (--performance --pinned-slice-us 500)
  # - Game process gets reniced (-10) and best-effort I/O priority 0
  # Everything automatically reverts to TLP auto & scx_lavd Auto when the game closes.
  programs.gamemode = {
    enable = true;
    enableRenice = true;
    settings = {
      general = {
        desiredgov = "performance";
        renice = 10;
        ioprio = 0;
        inhibit_screensaver = 1;
        softrealtime = "auto";
      };
      custom = {
        start = "${gamemodeStart}";
        end = "${gamemodeEnd}";
      };
    };
  };

  # ---- Laptop Power & System Services ---------------------------------------
  services = {
    pulseaudio.enable = false;
    power-profiles-daemon.enable = false;
    system76-scheduler.enable = lib.mkForce false;
    scx-loader = {
      enable = true;
      config = {
        default_sched = "scx_lavd";
        default_mode = "Auto";
        scheds.scx_lavd.auto_mode = ["--autopower"];
      };
    };
    # Automatic process priority tuning for Steam/Wine/Proton/native games and background tasks.
    ananicy = {
      enable = true;
      package = pkgs.ananicy-cpp;
      rulesProvider = pkgs.ananicy-rules-cachyos;
    };
    tlp = {
      enable = true;
      settings = {
        CPU_SCALING_GOVERNOR_ON_AC = "powersave";
        CPU_SCALING_GOVERNOR_ON_BAT = "powersave";

        CPU_ENERGY_PERF_POLICY_ON_BAT = "power";
        CPU_ENERGY_PERF_POLICY_ON_AC = "balance_performance";
        PLATFORM_PROFILE_ON_AC = "balanced";
        PLATFORM_PROFILE_ON_BAT = "low-power";
        MEM_SLEEP_ON_AC = "s2idle";
        MEM_SLEEP_ON_BAT = "s2idle";
        PCIE_ASPM_ON_AC = "default";
        PCIE_ASPM_ON_BAT = "powersupersave";
        SOUND_POWER_SAVE_ON_AC = "0";
        SOUND_POWER_SAVE_ON_BAT = "1";
        SOUND_POWER_SAVE_CONTROLLER = "Y";
        CPU_MIN_PERF_ON_BAT = 0;
        CPU_MAX_PERF_ON_BAT = 100;
        RUNTIME_PM_ON_AC = "auto";
        RUNTIME_PM_ON_BAT = "auto";
        USB_AUTOSUSPEND = 1;
      };
    };
    upower = {
      enable = true;
      percentageLow = 15;
      percentageCritical = 10;
      percentageAction = 4; # This is the "Save Me" threshold
      criticalPowerAction = "Hibernate";
    };

    fwupd.enable = true;
    # Storage I/O schedulers: `none` for NVMe, `mq-deadline` for SATA SSDs, `bfq` for HDDs.
    # Plus priority-70 udev rules for ATK Hub WebHID/WebUSB peripherals.
    udev = {
      packages = [atkHubUdevRules];
      extraRules = ''
        ACTION=="add|change", KERNEL=="nvme[0-9]n[0-9]", ATTR{queue/scheduler}="none"
        ACTION=="add|change", KERNEL=="sd[a-z]*|mmcblk[0-9]*", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="mq-deadline"
        ACTION=="add|change", KERNEL=="sd[a-z]*", ATTR{queue/rotational}=="1", ATTR{queue/scheduler}="bfq"
      '';
    };
    hardware.bolt.enable = true;
    thermald.enable = true;

    resolved = {
      enable = true;
      settings = {
        Resolve = {
          FallbackDNS = ["1.1.1.1" "8.8.8.8"];
          DNSSEC = "allow-downgrade";
        };
      };
    };

    usbmuxd.enable = true;

    syncthing = {
      enable = true;
      openDefaultPorts = true;
      user = "mate";
      dataDir = "/home/mate/";
      configDir = "/home/mate/.config/syncthing";
    };

    tailscale.useRoutingFeatures = "both";

    printing = {
      enable = true;
      startWhenNeeded = true;
      browsed.enable = false;
      drivers = [pkgs.epson-escpr];
    };
  };

  environment.etc."strongswan.conf".text = ''
    charon-nm {
      plugins {
        include ${pkgs.strongswan}/etc/strongswan.d/charon/*.conf
      }
      # Megadjuk a Nix Store-ban lévő plugin könyvtárat
      plugin_dir = ${pkgs.strongswan}/lib/ipsec/plugins
    }
  '';

  # ---- Sudo & Security Wrappers ---------------------------------------------
  environment.systemPackages = [hcsTlpMode];

  security = {
    rtkit.enable = true;

    # High open-file and memlock limits for Proton Esync/Fsync and PipeWire audio.
    pam.loginLimits = [
      {
        domain = "*";
        type = "soft";
        item = "nofile";
        value = "524288";
      }
      {
        domain = "*";
        type = "hard";
        item = "nofile";
        value = "524288";
      }
      {
        domain = "@audio";
        type = "-";
        item = "memlock";
        value = "unlimited";
      }
    ];

    # Allow GameMode (members of the `gamemode` group) to switch scx_loader modes without a prompt.
    polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (action.id == "org.scx.loader.manage-schedulers" &&
            subject.isInGroup("gamemode")) {
          return polkit.Result.YES;
        }
      });
    '';

    sudo = {
      enable = true;
      extraRules = [
        {
          commands = [
            {
              command = "${pkgs.systemd}/bin/systemctl suspend";
              options = ["NOPASSWD"];
            }
            {
              command = "${hcsTlpMode}/bin/hcs-tlp-mode";
              options = ["NOPASSWD"];
            }
            {
              command = "/run/current-system/sw/bin/tlp-stat";
              options = ["NOPASSWD"];
            }
            {
              command = "${pkgs.systemd}/bin/reboot";
              options = ["NOPASSWD"];
            }
            {
              command = "${pkgs.systemd}/bin/poweroff";
              options = ["NOPASSWD"];
            }
            {
              command = "/run/current-system/sw/bin/tee /sys/bus/platform/drivers/ideapad_acpi/VPC2004\\:00/conservation_mode";
              options = ["NOPASSWD"];
            }
            {
              command = "/run/current-system/sw/bin/tee /sys/firmware/acpi/platform_profile";
              options = ["NOPASSWD"];
            }
          ];
          users = ["mate"];
          groups = ["wheel"];
        }
      ];
      extraConfig = with pkgs; ''
        Defaults:picloud secure_path="${lib.makeBinPath [
          systemd
        ]}:/nix/var/nix/profiles/default/bin:/run/current-system/sw/bin"
      '';
    };
  };

  system.stateVersion = "24.05"; # Did you read the comment?
}
