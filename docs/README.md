# NixOS Flake Documentation

This repository contains the NixOS flake configuration for `matevono` (laptop), `matenix` (desktop PC), `homelab` (home server), and `nyaralo-pi` (Raspberry Pi 3B+ smart heating hub).

## Structure

```text
.
├── flake.nix                  # Flake inputs and nixosConfigurations
├── flake.lock
├── AGENTS.md                  # Instructions for AI coding agents
├── docs/                      # Project documentation
│   ├── common.md              # Shared module (modules/common.nix)
│   ├── matevono.md            # Laptop host (hosts/matevono/)
│   ├── matenix.md             # Desktop gaming host (hosts/matenix/)
│   ├── homelab.md             # Server host (hosts/homelab/)
│   └── nyaralo-pi.md          # Vacation home Pi 3B+ host (hosts/nyaralo-pi/)
├── modules/
│   ├── common.nix             # Shared system settings, nix-ld, Tailscale, CLI tools
│   ├── eac.nix                # Shared Easy Anti-Cheat (Linux v2) specialisation
│   └── xpad-gip-wake.c        # Userspace Xbox GIP wake daemon for in-tree xpad under EAC
└── hosts/
    ├── matevono/              # Laptop configuration + Home Manager
    ├── matenix/               # Desktop PC configuration + Home Manager
    ├── homelab/               # Server configuration, services, backups, Docker configs
    └── nyaralo-pi/            # Raspberry Pi 3B+ (aarch64-linux) local-first smart heating hub
```

## Flake Inputs & Hosts

Defined in `flake.nix` for `x86_64-linux`:

| Input | Source | Purpose |
| --- | --- | --- |
| `nixpkgs` | `NixOS/nixpkgs/nixos-26.11` | Base package set for `homelab` |
| `nixpkgs-unstable` | `NixOS/nixpkgs/nixos-unstable` | Base system for `matevono`, `matenix`, and Home Manager |
| `home-manager` | `nix-community/home-manager` | User environment management for `mate` on `matevono` and `matenix` |
| `vscode-server` | `nix-community/nixos-vscode-server` | Remote VS Code server support on `homelab` |
| `t3code` | `rodeyseijkens/t3code-nix` | T3 Code nightly package for desktop hosts |
| `helium` | `amaanq/helium-flake` | Helium browser (`helium-widevine`) user package for desktop hosts |
| `nix-cachyos-kernel` | `xddxdd/nix-cachyos-kernel` | Prebuilt CachyOS-signed EAC kernel & `epic-eac` module for `matevono` and `matenix` |
| `pods` | `superultrainc/pods` | Superwhisper Pods (`pods`/`pods-ctl` + `podsd.service`) AirPods integration for `matevono` and `matenix` |
| `ardia` | `ardia-browser/ardia` | Ardia browser (`ardia`) user package for desktop hosts (currently enabled on `matenix`) |

### `nixosConfigurations`

- **`matevono`**: Built with `nixpkgs-unstable`, imports `hosts/matevono/`, `modules/eac.nix`, and `home-manager` (`hosts/matevono/home.nix`). See [matevono.md](matevono.md).
- **`matenix`**: Built with `nixpkgs-unstable`, imports `hosts/matenix/`, `modules/eac.nix`, and `home-manager` (`hosts/matenix/home.nix`). See [matenix.md](matenix.md).
- **`homelab`**: Built with `nixpkgs` (26.11), imports `vscode-server` and `hosts/homelab/`. See [homelab.md](homelab.md).
- **`nyaralo-pi` / `nyaralo-pi-sd`**: Built with `nixpkgs` (26.11) for `aarch64-linux`, imports `hosts/nyaralo-pi/` (including self-contained `heating.nix` + `heating-controller/`, plus `sd-image-aarch64.nix` for `nyaralo-pi-sd`). See [nyaralo-pi.md](nyaralo-pi.md).

## Common Commands

```bash
# Rebuild and switch local host
sudo nixos-rebuild switch --flake .#matevono
sudo nixos-rebuild switch --flake .#matenix
sudo nixos-rebuild switch --flake .#homelab

# Dry-build without activating
nixos-rebuild dry-build --flake .#matevono
nixos-rebuild dry-build --flake .#matenix

# Format Nix files
alejandra .

# Update flake inputs
nix flake update
```
