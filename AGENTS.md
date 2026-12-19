# Agent Instructions

## Repository Overview

This repository is a multi-host NixOS flake ([flake.nix](flake.nix)) managing three `x86_64-linux` hosts and one `aarch64-linux` Raspberry Pi 3B+ host:

- `matevono` (`hosts/matevono/`) — Lenovo Yoga 14IMH9 laptop running `nixos-unstable`, Hyprland (UWSM) + Quickshell, COSMIC desktop/greeter, and Home Manager.
- `matenix` (`hosts/matenix/`) — Desktop gaming/workstation PC (Intel i5-12400F + AMD RX 6600) running `nixos-unstable`, Zen kernel, LACT, GameMode/`scx_lavd`/`ananicy-cpp`, Hyprland (UWSM) + Quickshell, COSMIC, EAC, and Home Manager.
- `homelab` (`hosts/homelab/`) — Home server running `nixos-26.11`, Nginx reverse proxy, CUPS/Avahi, Samba, Docker Compose services, and automated off-site backups.
- `nyaralo-pi` (`hosts/nyaralo-pi/`, plus `nyaralo-pi-sd` SD image target) — Raspberry Pi 3B+ (`aarch64-linux`) running `nixos-26.11`, native Mosquitto, Zigbee2MQTT (`2.14.4`), Avahi mDNS (`nyaralo-pi.local`), Tailscale, `iwd` Wi-Fi, and self-contained `nyaralo-heating` (`heating.nix` + `heating-controller/`).
- `modules/common.nix` — Shared NixOS configuration imported by all hosts.
- `modules/eac.nix` — Shared Easy Anti-Cheat (Linux v2) specialisation imported by desktop hosts.
- `docs/` — Project documentation describing what each host and module does.

## Working Guidelines

- **Git workflow**: Always commit your changes to git, or create a new branch if needed (for example, when working on a separate feature/fix or when the current branch already has unrelated work). Do not leave completed changes uncommitted unless the user explicitly asks not to commit.
- **Formatting**: Format modified `.nix` files with `alejandra`.
- **Verification**: After editing Nix files, validate evaluation/builds when possible (e.g., `nix flake check` or `nixos-rebuild dry-build --flake .#<host>`).
- **External dotfiles**: `matevono` desktop configs (Hyprland, Quickshell, lock screen) live in `~/dotfiles` and `~/hypr-cosmic-shell`, not in this repository. Keep system-level PAM stacks, portals, systemd user units, and runtime packages in `hosts/matevono/desktop.nix` aligned with those configs. Note that Hyprland uses Lua config (`hyprland.lua`), so `hyprctl eval` and `hyprctl dispatch` take Lua expressions (`hl.monitor(...)`, `hl.dsp.*(...)`) rather than legacy `hyprctl keyword` / hyprlang syntax.
- **Documentation**: Keep `docs/` accurate to the active configuration. Document what modules and services currently do, and omit disabled or deprecated configurations.
