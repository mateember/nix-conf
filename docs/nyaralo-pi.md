# `nyaralo-pi` Host Documentation

Raspberry Pi 3B+ (`aarch64-linux`, 1 GB RAM) running `nixos-26.11` (stable) as the local-first smart heating hub for the vacation home.

## Hardware & Base Configuration (`hosts/nyaralo-pi/default.nix`)

- **Architecture / Channel:** `aarch64-linux`, `nixos-26.11` (stable).
- **Bootloader:** `boot.loader.generic-extlinux-compatible` (U-Boot / Pi 3B+ compatible); root filesystem mounted with `noatime` to reduce microSD wear.
- **RAM & SD-Card Longevity:**
  - `zramSwap` enabled (50% RAM).
  - `services.earlyoom` enabled.
  - `systemd-journald` configured to `Storage=volatile` (`RuntimeMaxUse=32M`).
  - Weekly `nix.gc` (`--delete-older-than 7d`) and `auto-optimise-store = false`.
- **Hardware Watchdog:** `bcm2835_wdt` kernel module with `systemd.settings.Manager.RuntimeWatchdogSec = "14s"` (hardware auto-reboot if kernel/systemd ever hangs).
- **Wireless / Migration Toggle:**
  - `hardware.enableRedistributableFirmware = true`, `cfg80211.ieee80211_regdom=HU`, `iwd` NetworkManager Wi-Fi backend, `scanRandMacAddress = false`, `powersave = false`, and `brcmfmac.feature_disable=0x82000 roamoff=1` for stable 5 GHz Wi-Fi on Pi 3B+ during home dry-run.
  - Set `disableWifi = true` in `hosts/nyaralo-pi/default.nix` once moved to Ethernet at the vacation home to blacklist `brcmfmac`/`brcmutil` and avoid 2.4 GHz Zigbee interference.
- **Networking & Remote Access:**
  - Hostname `nyaralo-pi`, NetworkManager, OpenSSH, Tailscale (`useRoutingFeatures = "server"` ready for `--advertise-routes` subnet routing to reach the ESP32 / router remotely), and Avahi mDNS (`nyaralo-pi.local` for the ESP32 OpenTherm controller).
  - Firewall allows TCP `22` (SSH), `1883` (Mosquitto MQTT), `8080` (Zigbee2MQTT UI), and `8099` (emergency heating Web UI).
- **Failure Alerts (`hosts/nyaralo-pi/alerts.nix`):**
  - `notify-failure@<unit>.service` webhook alerting (`ntfy.sh`, Discord, or Telegram via `/etc/nyaralo-secrets/notify-webhook`) attached to `mosquitto`, `zigbee2mqtt`, and `nyaralo-heating`.
- **Secret Bootstrap (`nyaralo-init-secrets`):**
  - Interactive root helper that creates `/etc/nyaralo-secrets/` (`0700`) with per-user Mosquitto password files, a stable 16-byte Zigbee `network_key` + MQTT password in `z2m.env`, and `heating-controller.env`.
  - No secrets ever enter git or `/nix/store`.

## Services (`hosts/nyaralo-pi/services.nix`)

All services run natively under `systemd` (no Docker daemon overhead on the 1 GB Pi 3B+) and are gated on `/etc/nyaralo-secrets/*` via `ConditionPathExists` so first boot stays clean until `sudo nyaralo-init-secrets` runs:

1. **`services.mosquitto`**: Local authenticated MQTT broker on `0.0.0.0:1883` with 4 accounts (`nyaralo_z2m`, `nyaralo_controller`, `nyaralo_boiler`, `nyaralo_bridge`) and SD-friendly `autosave_interval = 1800`.
2. **`services.zigbee2mqtt`**: Native `nixos-26.11` package (`2.14.4`), `adapter: ember`, fixed Zigbee **channel 25**, `base_topic: nyaralo_z2m`, `device_options.retain = true` (instant TRV state recovery after controller restarts), Home Assistant MQTT discovery enabled, console-only logging (`warning`), web UI on `:8080`.
3. **`services.nyaralo-heating`**: Self-contained module in `hosts/nyaralo-pi/heating.nix` packaging `hosts/nyaralo-pi/heating-controller/`, runs the local-first Python heating controller (`occupied_heating_setpoint`, strict 7 °C frost enforcement, upstairs manual override in `Csak földszint` mode, `system_mode`/`running_state` valve filtering, Pi-side DS18B20 backup frost protection), publishes Pi system health telemetry (`cpu_temp`, `ram_percent`, `disk_percent`, `uptime`) to Home Assistant, and serves the built-in Hungarian emergency Web UI on `:8099` (exposed remotely via `tailscale serve`).
4. **`nyaralo-boiler-proxy`**: Lightweight `aiohttp` HTTP/SSE proxy (`127.0.0.1:8088` -> `nyaralo-boiler.local:80`) resolving mDNS via glibc `nss-mdns4` and stripping oversized `Tailscale-*`/`Cookie` request headers so `tailscale serve --https=8443 http://127.0.0.1:8088` works cleanly with ESP32's small HTTP header buffer.

## Building & Deploying (Always from a Dev Machine!)

Never run `nixos-rebuild` on the 1 GB Pi 3B+. Build and deploy from `matevono` or `matenix` (with `boot.binfmt.emulatedSystems = ["aarch64-linux"];`):

```bash
# Build a ready-to-flash NixOS SD card image
nix build .#nixosConfigurations.nyaralo-pi-sd.config.system.build.sdImage

# Deploy updates remotely over SSH / Tailscale
nixos-rebuild switch --flake .#nyaralo-pi --target-host mate@nyaralo-pi.local --sudo
```
