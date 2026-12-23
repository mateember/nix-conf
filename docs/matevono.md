# Host: `matevono`

`hosts/matevono/` configures the Lenovo Yoga 14IMH9 (Intel Meteor Lake) laptop using `nixpkgs-unstable` and Home Manager.

## Files

- `default.nix` — Hardware, boot/Limine, networking/firewall, power management, sleep workarounds, sudo rules, and core services.
- `patcher.nix` — Custom `eDP-1` display EDID firmware and display kernel parameters.
- `desktop.nix` — Hyprland (UWSM) + Quickshell runtime environment, COSMIC desktop/greeter, PipeWire, Howdy/KWallet PAM, portals, and fonts.
- Shared `modules/eac.nix` — Easy Anti-Cheat (Linux v2) `eac` specialisation using upstream `xddxdd/nix-cachyos-kernel`, Limine rebuild hook (`cachyos-eac-deploy`), and `cachyos-eac-boot-once`/`cachyos-eac-verify` helpers.
- `packages.nix` — System-wide CLI tools, diagnostics, compilers, browsers, and GUI applications.
- `sunshine.nix` — Sunshine game-stream host (Moonlight) with a per-session Hyprland headless virtual monitor.
- `virtualisation.nix` — Libvirt/QEMU/KVM and Docker packages.
- `home.nix` — Home Manager configuration for `mate`.
- `hardware-configuration.nix` — Btrfs subvolumes (`nixroot` -> `/`, `home` -> `/home`, `Games` -> `/home/mate/Games`, mounted with `compress=zstd:1` and `noatime`), automounted vfat `/boot` (`noauto,x-systemd.automount`, `0077` masks), 34 GiB swapfile + zramSwap, Intel microcode, and `rtl-sdr`.
- `assets/` — Custom display EDID (`customedid.bin`) and Limine wallpaper images (`im1.jpeg`, `im2.jpeg`).

## Boot, Graphics & Hardware (`default.nix`, `patcher.nix`)

- **Kernel & GPU**: Uses `linuxPackages_latest` with stock `i915` in initrd, `iommu.passthrough=1`, and `split_lock_detect=off` (prevents Intel Meteor Lake split-lock throttling stutters in Proton/Windows games; CSME updated to `18.1.21.2911` to address the Meteor Lake GT0 GuC RC6/TLB hang, `drm/i915#14469`). Loads `i2c-dev`, `coretemp`, and in-tree `ntsync` (for Proton kernel NT synchronization). `patcher.nix` loads `customedid.bin` for `eDP-1`. Uses `pkgs.mesa` (64-bit + 32-bit) with Intel Arc compute/media packages (`intel-compute-runtime`, `vpl-gpu-rt`, `intel-media-driver`, `level-zero`, `openvino`, `LIBVA_DRIVER_NAME=iHD`).
- **VM, Gaming Sysctl & I/O Tuning**: Sets ZRAM/writeback tuning (`vm.page-cluster = 0`, `vm.swappiness = 100`, `vm.dirty_background_bytes = 64 MiB`, `vm.dirty_bytes = 256 MiB`), gaming/low-latency sysctl (`vm.max_map_count = 2147483642`, `kernel.nmi_watchdog = 0`, `kernel.split_lock_mitigate = 0`, `fs.file-max = 2097152`), high PAM `nofile` (`524288`) / `@audio memlock unlimited`, and udev storage I/O schedulers (`none` for NVMe, `mq-deadline` for SATA SSDs, `bfq` for HDDs). Disables `NetworkManager-wait-online.service` and `systemd-boot-random-seed.service` (keeping `/boot` unmounted at boot), and provides full unit replacements for `systemd-user-sessions.service` (decoupled from `network.target` so `greetd` does not wait for NetworkManager/nftables) and `systemd-binfmt.service` (pulled in by `multi-user.target` instead of blocking `sysinit.target`).
- **Extra Kernel Modules & Peripherals**: `xone` and `xpadneo` for Xbox controllers (`xpad` blacklisted), `v4l2loopback`, `acpi_call`, `i2c-dev` (DDC/CI monitor brightness), `sof-firmware`, Bluetooth (experimental features enabled, off on boot), SANE (`sane-airscan`), and priority-70 `uaccess` udev rules (`70-atk-hub.rules`) granting WebHID/WebUSB access to ATK/VXE peripherals (VIDs `373b`, `3554`) for ATK Hub.
- **Bootloader & Plymouth**: Limine with Secure Boot enabled, 3-second timeout, 4 max generations, Nord-themed `2880x1800` UI, a Windows EFI chainload entry, and `darth_vader` Plymouth boot splash.
- **Easy Anti-Cheat (EAC Linux v2)** (`modules/eac.nix`): Uses official upstream `xddxdd/nix-cachyos-kernel` (default `master` branch, fetching from `archive.cachyos.org`—no manual kernel pinning) for the prebuilt, CachyOS-signed `linux-cachyos-eac` kernel, `systemd-boot-cachyos-signed`, and `nixosModules.epic-eac` (`services.epic-eac.enable = true`). Defines an `eac` specialisation with EAC kernel parameters, a switch inhibitor (always use `nixos-rebuild boot` when booted into EAC), a Limine rebuild hook (`cachyos-eac-deploy`, `x-systemd.automount`-safe) that publishes verified payloads to `/boot/EFI/cachyos-eac/` along with `/boot/loader/loader.conf` (`default limine.conf`, `timeout 3`, `editor no`) and `/boot/loader/entries/limine.conf` (chainloading `/EFI/limine/BOOTX64.EFI` from `systemd-boot`), and `cachyos-eac-boot-once`/`cachyos-eac-verify` helpers. Out-of-tree kernel modules (`xone`, `xpadneo`, `v4l2loopback`, `acpi_call`) are excluded from the EAC specialisation (with in-tree `xpad` restored alongside the `xpad-gip-wake` daemon in `modules/xpad-gip-wake.c` + signed in-tree `usbmon` for already-plugged Xbox GIP controllers) while remaining active in normal NixOS generations. *Note: EAC kernel support in `xddxdd/nix-cachyos-kernel` is still marked experimental, and cleaner upstream NixOS/EAC integration may emerge in the future.*
- **Substituters**: Adds Cachix caches for COSMIC and Hyprland.

## Networking, Power & Workarounds (`default.nix`)

- **Networking**: NetworkManager (`wpa_supplicant`, `networkmanager-strongswan` with `/etc/strongswan.conf`, ModemManager disabled) and `systemd-resolved` (DNSSEC `allow-downgrade`, fallback DNS `1.1.1.1`/`8.8.8.8`).
- **Firewall (`nftables`)**: Opens ports for KDE Connect (`1714-1764` TCP/UDP), `24642` UDP, and `3389` TCP (Sunshine ports come from `sunshine.nix`); trusts `virbr0` and `vnet3`.
- **Power Management, GameMode & Scheduling**: TLP (Intel HWP `powersave` governor on AC/battery with `balance_performance`/`power` EPP, `balanced`/`low-power` platform profile, `default`/`powersupersave` PCIe ASPM, `auto` runtime PM, `s2idle`, USB autosuspend), `scx-loader` (`scx_lavd` in `Auto` mode with `--autopower`), `ananicy-cpp` with `ananicy-rules-cachyos`, and UPower (hibernates at 4% battery). GameMode (`programs.gamemode`, configured in `default.nix`) automatically switches `hcs-tlp-mode` to `performance` (AC mode, `performance` Lenovo EC `platform_profile` for max TDP/fans, `performance` CPU governor & EPP), switches `scx_lavd` to `gaming` (`--performance --pinned-slice-us 500`, passwordlessly via Polkit for the `gamemode` group), renices the game (`-10`) with best-effort I/O priority `0`, and restores `scx_lavd` `auto` + `hcs-tlp-mode auto` on exit. Disables COSMIC's `system76-power` and `system76-scheduler` daemons so they do not conflict with TLP or GameMode. Enables `fwupd`, Thunderbolt `bolt`, `thermald`, `usbmuxd`, `syncthing`, Tailscale exit/subnet routing (`both`), and socket-activated CUPS (`epson-escpr`, `cups-browsed` disabled).
- **Sleep/Resume Workarounds**:
  - Sets `HibernateMode = "shutdown"` to prevent ACPI reboot-on-hibernate bugs.
  - `workaround-reset-xhci-driver-after-resume-if-needed` checks `lsusb` for the integrated `Luxvisions` camera after resume and reloads `xhci_pci`/`xhci_hcd` if missing.
- **Security**: Passwordless `sudo` rules for `systemctl suspend`/`reboot`/`poweroff`, immutable `/nix/store` power-mode helper `hcs-tlp-mode`, `tlp-stat`, and battery conservation/platform profile sysfs paths.

## Sunshine Streaming (`sunshine.nix`)

- **Manual, no service**: Nix only installs the `sunshine` package and the system pieces it needs; there is no `services.sunshine` and no systemd unit. Start it from a terminal inside Hyprland with `sunshine` (Ctrl-C stops it), or detached with `setsid -f sunshine >/dev/null 2>&1`. Web UI / pairing PIN at `https://localhost:47990`. Config (`sunshine.conf`, `apps.json`), pairing credentials and state all live in `~/.config/sunshine/` and are not managed by Nix, so web UI edits persist.
- **Capture & Encode** (in `~/.config/sunshine/sunshine.conf`): `capture = wlr` (wlr-screencopy, no `CAP_SYS_ADMIN` wrapper), `output_name = REMOTE`, VA-API on `/dev/dri/renderD128`, `fec_percentage = 20`.
- **Virtual Monitor**: Apps `Desktop` and `Steam Big Picture` run `~/.scripts/sunshine.sh start|stop` (from `~/dotfiles`) as prep-cmd, creating a Hyprland headless `REMOTE` output at the Moonlight client's resolution/FPS right of the laptop panel and holding a systemd `idle:sleep:handle-lid-switch` inhibitor while streaming. The laptop panel stays on unless the lid is closed.
- **Network**: `sunshine.nix` opens TCP `47984`, `47989`, `47990`, `48010` and UDP `47998-48000`, `48002`, `48010` on all interfaces (LAN and Tailscale); Avahi publishes the host for Moonlight discovery. It also loads the `uinput` kernel module and installs Sunshine's udev rules for virtual input devices.

## Desktop & Authentication (`desktop.nix`)

- **Sessions**: Enables Hyprland (`withUWSM = true`, `xwayland.enable = true`, Lua config via `hyprland.lua`) and COSMIC desktop with `cosmic-greeter` (Wayland-only, `services.xserver.enable = false`). External dotfiles in `~/dotfiles` supply the Hyprland and Quickshell configs.
- **Audio & Portals**: PipeWire (ALSA 32-bit, PulseAudio compat, default dynamic quantum) and `xdg-desktop-portal` configured for Hyprland screen sharing, COSMIC file chooser, and KWallet secret storage.
- **Howdy & KWallet PAM**:
  - `howdy` using the IR camera by-path device (`dark_threshold = 75`, `timeout = 3`; the integrated IR emitter is driven natively by the camera firmware).
  - Global Howdy PAM is disabled so login via `cosmic-greeter`/`greetd` still uses a password and unlocks KWallet (`pam_kwallet_init` runs via the `hyprland-kwallet-unlock` user service in Hyprland).
  - Howdy is enabled only on the lock-screen PAM services (`qs-lock-face`, `hyprlock`, `swaylock`); `qs-lock` remains password-only so typing a password never blocks on a face scan, and `sudo`/`su`/`polkit-1`/`systemd-run0` use password authentication.
- **Session Services & Helpers**:
  - `polkit-gnome-authentication-agent-1` runs only outside Hyprland (`!XDG_CURRENT_DESKTOP=Hyprland`); Quickshell handles polkit in Hyprland.
  - `nm-applet` XDG autostart is disabled everywhere (`Hidden=true` in `~/.config/autostart/nm-applet.desktop`) while keeping `nm-connection-editor` installed.
  - `services.hypridle` is scoped to Hyprland with system/user profile PATHs.
  - `mpris-proxy.service` is enabled on `graphical-session.target` to forward Bluetooth AVRCP stem controls (double/triple-press track skipping) to MPRIS players.
  - `hcs-calendar-events` wraps `~/.config/quickshell/scripts/calendar-events.py` with PyGObject and Evolution Data Server GI typelibs (`evolution-data-server`, `gnome-online-accounts`).

## Packages, Virtualisation & Home Manager

- **`packages.nix`**: Installs `fish`, `zsh`, desktop/GUI/3D/audio `nix-ld` libraries, Steam (with Remote Play firewall), Gamescope (`capSysNice = true`), `vulkan-tools`, `programs.appimage` (`binfmt = true`, `appimage-run` extended with WebKitGTK 4.1, GTK3, libsoup 3, libayatana-appindicator, glib-networking, gsettings-desktop-schemas, and PulseAudio), `nautilus` with `nautilus-open-any-terminal` (`kitty`), hardware/networking diagnostics, C/C++/Python/`octaveFull`/`texliveFull` toolchains, `rtl-sdr`, `firefox`, terminals (`kitty`, `ghostty`, `konsole`), and Android/iOS tools. Allows insecure `ventoy`.
- **`virtualisation.nix`**: Enables socket-activated `libvirtd` (QEMU/KVM, `virtiofsd`, `swtpm`, `onBoot = "ignore"`), `virt-manager`, SPICE USB redirection, and socket-activated `docker` (`enableOnBoot = false`, `overlay2` storage driver).
- **`home.nix` (`stateVersion = "25.11"`)**: Configures `git` (with `gh` credential helper), `gh`, `java`, `nix-index`, `direnv`/`nix-direnv`, `helium-widevine` (from `amaanq/helium-flake`), IDEs/editors (`neovim`, `vscode-fhs`, `zed-editor-fhs`, `arduino-ide`, `lmstudio`, `antigravity-hub`, `opencode`, `t3code-nightly`), `naps2` (document scanning via SANE/`sane-airscan`), `quickshell` + lock/idle tools (`hyprlock`, `swayidle`, `swaylock-effects`, `sunsetr`), `kdeconnect`, Superwhisper Pods (`services.pods.enable = true`, providing `pods`/`pods-ctl` and `podsd.service` with StatusNotifierItem tray integration and a 64 kHz PipeWire microphone source), and a daily `bing-wallpaper` user timer calling `~/.scripts/bingpaper.sh`.
