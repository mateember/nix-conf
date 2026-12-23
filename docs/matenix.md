# Host: `matenix`

`hosts/matenix/` configures a desktop gaming/workstation PC (Intel Core i5-12400F + AMD Radeon RX 6600) based on `matevono` using `nixpkgs-unstable`, the Zen kernel, LACT GPU tuning, automatic gaming performance switching, Easy Anti-Cheat (Linux v2), and Home Manager—with all laptop-specific power management, firmware workarounds, and biometric hardware removed.

## Files

- `default.nix` — Desktop hardware (`amdgpu` OverDrive/OpenCL, Mesa), Zen kernel, Limine bootloader, gaming/performance tuning (`gamemode`, `scx-loader`, `ananicy-cpp`, `lact`, sysctl/I/O rules), networking/firewall, sudo/Polkit rules, and core services.
- `desktop.nix` — Hyprland (UWSM) + Quickshell runtime environment, `greetd` boot auto-login into Hyprland with immediate session lock (`hcs-autologin-lock.service`, falling back to `cosmic-greeter` on logout), no-sleep desktop `hypridle` config, COSMIC desktop/greeter, PipeWire, password-only lock-screen PAM + KWallet unlock, portals, RADV Vulkan default, and fonts.
- `packages.nix` — System-wide CLI tools, GPU diagnostics (`amdgpu_top`, `vulkan-tools`), Steam (with Gamescope session & LAN transfer firewall), Gamescope (`CAP_SYS_NICE`), compilers, browsers, and GUI applications.
- `sunshine.nix` — Sunshine game-stream host (Moonlight) auto-started as a Hyprland `systemd --user` service with VA-API encoding on the RX 6600.
- `virtualisation.nix` — Socket-activated Libvirt/QEMU/KVM and Docker.
- `home.nix` — Home Manager configuration for `mate`.
- `hardware-configuration.nix` — Hardware scan for Intel i5-12400F (`kvm-intel`, Intel microcode, ZRAM + swapfile, Btrfs subvolumes for `/`, `/home`, and `/home/mate/Games`, automounted `/boot`, and the 2 TB `HDD` NTFS drive mounted at `/mnt/HDD` via `ntfs3`).
- Shared `modules/eac.nix` — Easy Anti-Cheat (Linux v2) `eac` specialisation using upstream `xddxdd/nix-cachyos-kernel`, Limine rebuild hook (`cachyos-eac-deploy`), and `cachyos-eac-boot-once`/`cachyos-eac-verify` helpers.

## Kernel, GPU & Undervolting (`default.nix`)

- **Zen Kernel**: Uses `pkgs.linuxPackages_zen` (1000 Hz tick rate, full `PREEMPT`, built-in `NTSYNC`, `ZEN_INTERACTIVE`, and `sched_ext`). Sets `iommu.passthrough=1` and `split_lock_detect=off` (prevents Intel Alder Lake split-lock throttling stutters in Proton/Windows games). Extra modules: `xone`, `xpadneo` (`xpad` blacklisted), `v4l2loopback`, `i2c-dev` (DDC/CI monitor brightness), `coretemp`.
- **AMD RX 6600 (`amdgpu`)**: Loads `amdgpu` asynchronously in stage 2 (`hardware.amdgpu.initrd.enable = false`, keeping the initrd small and avoiding a ~5s stage-1 module load/verification stall), and enables OverDrive (`hardware.amdgpu.overdrive.enable = true`, unlocking `pp_od_clk_voltage` and the VBIOS max power cap), ROCm OpenCL (`hardware.amdgpu.opencl.enable = true`), and 64-bit/32-bit Mesa (`AMD_VULKAN_ICD=RADV`).
- **LACT (`services.lact`)**: Runs `lactd` and installs the `lact` GUI. `services.lact.settings` is intentionally left unset so `/etc/lact/config.yaml` remains writable from the GUI (LACT keys GPUs by their exact PCI + subsystem ID from `lact cli list-gpus`, and the GUI provides a safety revert timer when testing undervolts).
  - Recommended RX 6600 starting point in LACT GUI (`OC` tab):
    - Raise **Power Usage Limit** to the card's VBIOS maximum (typically ~120 W / +20% on RX 6600).
    - Apply a **Voltage Offset** starting around `-50 mV` (many RX 6600 cards are stable down to `-70` to `-90 mV`; stress-test in steps).
    - Keep **Performance Level** on `Automatic` in the default profile so the card idles quietly, and optionally add a **Gaming** profile triggered by **GameMode** with Power Profile Mode set to `3D_FULL_SCREEN` and a steeper fan curve.
  - Once verified stable, you can optionally copy `/etc/lact/config.yaml` into `services.lact.settings` to manage it declaratively.

## Performance & Automatic Gaming Boost (`default.nix`, `packages.nix`)

- **GameMode (`programs.gamemode`)**: Automatically engages max performance whenever a game runs with `gamemoderun %command%` (Steam/Lutris/Heroic) or links `libgamemode`:
  - Switches Intel 12400F CPU governor to `performance` (full HWP turbo responsiveness).
  - Switches RX 6600 `power_dpm_force_performance_level` to `high` (`gpu_device = 0`, since the 12400F has no iGPU).
  - Switches `scx_lavd` to `gaming` mode (`--performance --pinned-slice-us 500`) passwordlessly via a Polkit rule for the `gamemode` group.
  - Applies `renice = 10` (`-10` nice), `ioprio = 0`, and screensaver inhibition.
  - Reverts CPU governor, GPU DPM level, and `scx_lavd` (`auto`) automatically when the game exits.
- **CPU Scheduler & Process Priority**: Runs `scx-loader` (`scx_lavd` in desktop `Auto` mode) and `ananicy-cpp` with `ananicy-rules-cachyos` (automatically prioritizes Steam/Wine/Proton/native games and deprioritizes background workloads even without `gamemoderun`). Disables COSMIC's `system76-power` and `system76-scheduler` daemons and `power-profiles-daemon` so nothing conflicts with GameMode or `scx_lavd`.
- **Sysctl, Limits & Storage I/O**: Sets `vm.max_map_count = 2147483642`, `kernel.nmi_watchdog = 0`, `kernel.split_lock_mitigate = 0`, `fs.file-max = 2097152`, ZRAM tuning (`vm.page-cluster = 0`, `vm.swappiness = 100`, `vm.dirty_background_bytes = 64 MiB`, `vm.dirty_bytes = 256 MiB`), high PAM `nofile` (`524288`) / `@audio memlock unlimited`, udev I/O schedulers (`none` for NVMe, `mq-deadline` for SATA SSDs, `bfq` for HDDs), and priority-70 `uaccess` udev rules (`70-atk-hub.rules`) granting WebHID/WebUSB access to ATK/VXE peripherals (VIDs `373b`, `3554`) for ATK Hub.
- **Gamescope & Steam**: Enables `programs.gamescope` with `capSysNice = true`, `programs.steam.gamescopeSession.enable = true`, Remote Play, and local network game transfers.

## Bootloader & Easy Anti-Cheat (`default.nix`, `modules/eac.nix`)

- **Limine**: Limine with Secure Boot enabled, 3-second timeout, 4 max generations, Nord-themed desktop UI (auto-detected resolution), and a Windows EFI chainload entry targeting the Windows ESP (`nvme1n1p1`). Plymouth is disabled (`boot.plymouth.enable = false`) to keep the initrd small and boot directly into the auto-locked Hyprland session.
- **Easy Anti-Cheat (Linux v2)** (`modules/eac.nix`): Defines the `eac` specialisation backed by official upstream `xddxdd/nix-cachyos-kernel` (`linuxPackages-cachyos-eac`, `systemd-boot-cachyos-signed`, `services.epic-eac.enable = true`). Publishes verified payloads to `/boot/EFI/cachyos-eac/` via Limine's rebuild hook (`cachyos-eac-deploy`), writes `/boot/loader/loader.conf` (`default cachyos-eac.conf`, `timeout 3`, `editor no`) and `/boot/loader/entries/limine.conf` (`Limine (Zen Kernel)` chainload to `/EFI/limine/BOOTX64.EFI`), strips out-of-tree modules (`xone`, `xpadneo`, `v4l2loopback`) while restoring in-tree `xpad` in EAC generations, and provides `cachyos-eac-boot-once` / `cachyos-eac-verify`. Put `CachyOS EAC` first in UEFI `BootOrder` to boot EAC by default and pick Limine from the 3-second `systemd-boot` menu whenever you want the Zen kernel.

## Desktop, Sunshine & Services (`desktop.nix`, `sunshine.nix`, `default.nix`, `home.nix`)

- **Desktop & Boot Auto-Login**: Same Hyprland (UWSM) + Quickshell + COSMIC + PipeWire + KWallet + portals setup as `matevono`, without Howdy IR face authentication or Intel VA-API overrides. On boot, `greetd`'s `initial_session` auto-logs `mate` into Hyprland (UWSM) and `hcs-autologin-lock.service` immediately locks the session via `lock.sh` (`WlSessionLock`); logging out falls back to `cosmic-greeter`.
- **Desktop Idle Policy (`hypridle`)**: Uses a desktop-specific `hypridle` config (`HYPRIDLE_CONFIG`) that locks at 4m 5s and turns monitors off (DPMS) at 4m 10s, with **no** automatic idle suspend (`before_sleep_cmd`/`after_sleep_cmd` remain active for explicit suspend).
- **Sunshine Streaming (`sunshine.nix`)**: Runs automatically in Hyprland via `sunshine.service` (`systemd --user`, bound to `graphical-session.target`), so Moonlight can connect and unlock the session even after an unattended reboot. User config (`~/.config/sunshine/{sunshine.conf,apps.json}`) stays mutable outside Nix (`capture = wlr`, `output_name = REMOTE`, VA-API on `/dev/dri/renderD128`, `prep-cmd` calling `~/.scripts/sunshine.sh start|stop`).
- **Networking & Services**: NetworkManager (`systemd-resolved`, `networkmanager-strongswan`, global `ethernet.wake-on-lan = 64`), Magic Packet Wake-on-LAN on the onboard Realtek RTL8125 NIC (`enp7s0`, via `systemd.network.links."40-enp7s0"` matching `PermanentMACAddress` with `99-default.link` naming preserved, plus `ethtool` installed for verification), `nftables` firewall (KDE Connect, Sunshine, Steam Remote Play & LAN transfers, `virbr0`/`vnet3`), Bluetooth enabled on boot, SANE (`sane-airscan`), `fwupd`, `usbmuxd`, `syncthing`, Tailscale routing (`both`), socket-activated CUPS (`epson-escpr`), and fast-boot systemd adjustments (`NetworkManager-wait-online` and `systemd-boot-random-seed` disabled so `/boot` stays unmounted at boot, plus full unit replacements for `systemd-user-sessions` and `systemd-binfmt` so `greetd` does not wait on `network.target` and AppImage `binfmt_misc` runs during `multi-user.target` instead of blocking `sysinit.target`).
- **Home Manager (`home.nix`)**: Installs user packages including `helium-widevine` (from `amaanq/helium-flake`), `ardia` (from `ardia-browser/ardia`), `t3code-nightly`, editors/IDEs, Quickshell (`quickshellWithMedia`), KDE Connect, Superwhisper Pods (`services.pods.enable = true`, providing `pods`/`pods-ctl`, `podsd.service` with StatusNotifierItem tray integration and a 64 kHz PipeWire microphone source, paired with BlueZ `Experimental = true` and the `mpris-proxy` user service in `desktop.nix` for AirPods stem track controls), and the daily `bing-wallpaper` timer.
