{
  config,
  lib,
  pkgs,
  ...
}: let
  # Switch scx_lavd between Gaming (--performance --pinned-slice-us 500) and Auto
  # whenever GameMode starts or ends.
  gamemodeStart = pkgs.writeShellScript "matenix-gamemode-start" ''
    ${pkgs.scx-loader}/bin/scxctl switch --mode gaming >/dev/null 2>&1 || true
    ${pkgs.libnotify}/bin/notify-send -a GameMode "GameMode active" "Max performance enabled (CPU, RX 6600, scx_lavd)" >/dev/null 2>&1 || true
  '';

  gamemodeEnd = pkgs.writeShellScript "matenix-gamemode-end" ''
    ${pkgs.scx-loader}/bin/scxctl switch --mode auto >/dev/null 2>&1 || true
    ${pkgs.libnotify}/bin/notify-send -a GameMode "GameMode ended" "Restored balanced desktop profile" >/dev/null 2>&1 || true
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
  bootOptSystemdUnits = pkgs.runCommand "matenix-boot-opt-units" {} ''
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
    ./sunshine.nix
    ./virtualisation.nix
  ];

  # ---- Hardware (Intel i5-12400F + AMD Radeon RX 6600) ----------------------
  hardware = {
    bluetooth = {
      enable = true;
      powerOnBoot = true;
      settings.General.Experimental = true;
    };
    # Disable COSMIC's system76-power daemon so it never conflicts with GameMode CPU governor switching.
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

    amdgpu = {
      initrd.enable = false; # Load amdgpu asynchronously via udev in stage 2 (avoids ~43 MiB initrd bloat and ~5s stage-1 block)
      overdrive.enable = true; # Unlocks pp_od_clk_voltage & max power cap for LACT undervolting/OC
      opencl.enable = true; # ROCm OpenCL runtime
    };

    graphics = {
      enable = true;
      enable32Bit = true;
      package = pkgs.mesa;
      package32 = pkgs.pkgsi686Linux.mesa;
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

  # Default systemd-boot (`CachyOS EAC`) to EAC while offering a chainload entry to Limine (Zen kernel).
  cachyosEac = {
    defaultEntry = "cachyos-eac.conf";
    timeout = 3;
    limineTitle = "Limine (Zen Kernel)";
  };

  # ---- Boot & Zen Kernel ----------------------------------------------------
  boot = {
    binfmt.emulatedSystems = ["aarch64-linux"];
    # Zen kernel: 1000 Hz, full preemption (PREEMPT), built-in NTSYNC, ZEN_INTERACTIVE, and sched_ext.
    # The `eac` specialisation in modules/eac.nix overrides this with the signed CachyOS EAC kernel.
    kernelPackages = pkgs.linuxPackages_zen;
    extraModulePackages = with config.boot.kernelPackages; [xone v4l2loopback xpadneo];
    kernelParams = [
      "iommu.passthrough=1"
      # Prevent Intel Alder Lake (12400F) split-lock throttling stutters in Proton/Windows games.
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

    plymouth.enable = false;

    loader = {
      timeout = 3;
      efi.efiSysMountPoint = "/boot";

      limine = {
        enable = true;
        secureBoot.enable = true;
        enableEditor = false;
        maxGenerations = 4;
        extraEntries = ''
          /Windows
          protocol: efi_chainload
          path: guid(6360f0ae-8346-4ac0-8075-f7333956fd35):/EFI/Microsoft/Boot/bootmgfw.efi
        '';
        style = {
          wallpapers = [../matevono/assets/im1.jpeg ../matevono/assets/im2.jpeg];
          wallpaperStyle = "stretched";
          graphicalTerminal = {
            margin = 40;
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
    hostName = "matenix";
    modemmanager.enable = lib.mkForce false;
    networkmanager = {
      enable = true;
      wifi.backend = "wpa_supplicant";
      plugins = [pkgs.networkmanager-strongswan];
      dns = "systemd-resolved";
      # Default Ethernet profiles to Magic Packet Wake-on-LAN (0x40 = 64).
      connectionConfig."ethernet.wake-on-lan" = 64;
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

  # ---- Systemd Boot Optimization & NIC Link Policy --------------------------
  systemd = {
    # Enable Magic Packet Wake-on-LAN on the onboard Realtek RTL8125 NIC (`enp7s0`).
    # Match by PermanentMACAddress (NixOS's `networking.interfaces.enp7s0.wakeOnLan`
    # emits `OriginalName=enp7s0`, which fails to match the kernel's initial `eth0`
    # name before renaming) and keep `99-default.link` naming/MAC policies intact.
    network.links."40-enp7s0" = {
      matchConfig.PermanentMACAddress = "d8:5e:d3:78:cd:f1";
      linkConfig = {
        NamePolicy = "keep kernel database onboard slot path";
        AlternativeNamesPolicy = "database onboard slot path mac";
        MACAddressPolicy = "persistent";
        WakeOnLan = "magic";
      };
    };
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
      # triggering boot.automount + fsck.fat and stalling sysinit.target by ~1s;
      # kernel CRNG is already seeded at 0s via UEFI RNG + Intel RDRAND).
      systemd-boot-random-seed.enable = false;
      virtqemud.serviceConfig.TimeoutStopSec = "5s";
      virtnetworkd.serviceConfig.TimeoutStopSec = "5s";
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
  # When a game runs with GameMode (`gamemoderun %command%` or native libgamemode):
  # - Intel 12400F governor switches to `performance` (full HWP turbo responsiveness)
  # - RX 6600 DPM performance level switches to `high`
  # - scx_lavd switches to `gaming` mode (--performance --pinned-slice-us 500)
  # - Game process gets reniced (-10) and best-effort I/O priority 0
  # Everything automatically reverts to balanced desktop defaults when the game closes.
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
      gpu = {
        apply_gpu_optimisations = "accept-responsibility";
        gpu_device = 0; # RX 6600 is always card0 (i5-12400F has no iGPU)
        amd_performance_level = "high";
      };
      custom = {
        start = "${gamemodeStart}";
        end = "${gamemodeEnd}";
      };
    };
  };

  # ---- Performance, GPU Control & Desktop Services --------------------------
  services = {
    pulseaudio.enable = false;
    power-profiles-daemon.enable = false;
    system76-scheduler.enable = lib.mkForce false;

    # LACT daemon & GUI for AMD RX 6600 undervolting, max power cap (+20% VBIOS limit),
    # custom fan curves, and automatic GameMode-triggered GPU profiles.
    # `settings` is intentionally left unset so `/etc/lact/config.yaml` stays writable
    # from the LACT GUI (LACT requires your card's exact PCI + subsystem ID from
    # `lact cli list-gpus`). Once tuned and stress-tested, you can optionally copy
    # `/etc/lact/config.yaml` into `services.lact.settings` to make it declarative.
    lact.enable = true;

    # sched_ext latency-aware scheduler (Auto at desktop, Gaming via GameMode hook).
    scx-loader = {
      enable = true;
      config = {
        default_sched = "scx_lavd";
        default_mode = "Auto";
      };
    };

    hardware.openrgb.enable = true;

    # Automatic process priority tuning for Steam/Wine/Proton/native games and background tasks
    # (works even for games launched without `gamemoderun`).
    ananicy = {
      enable = true;
      package = pkgs.ananicy-cpp;
      rulesProvider = pkgs.ananicy-rules-cachyos;
    };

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

    fwupd.enable = true;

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

  # ---- Security, Limits, Polkit & Sudo --------------------------------------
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
              command = "${pkgs.systemd}/bin/reboot";
              options = ["NOPASSWD"];
            }
            {
              command = "${pkgs.systemd}/bin/poweroff";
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

  system.stateVersion = "26.11";
}
