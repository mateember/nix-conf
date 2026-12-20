# Host: `homelab`

`hosts/homelab/` configures the home server on `nixpkgs` (`nixos-26.11`).

## Files

- `default.nix` — Boot, power management, firewall, packages, systemd services, and DDNS/SSL timers.
- `services.nix` — Docker, VS Code Server, Fail2ban, EarlyOOM, Fstrim, CUPS/Avahi, Nginx reverse proxy, and Samba.
- `smart-home.nix` — Custom `mosquitto` 2.1.4 service (without NixOS's `per_listener_settings true` so bridge→listener delivery works) with MQTT v5.0 (`try_private true`) Tailscale bridge to `nyaralo-pi`, Home Assistant (`8123`) & Apple HomeKit Bridge (`21063-21070`) firewall ports, and `homelab-init-nyaralo-bridge` setup helper.
- `alerts.nix` — `smartd` disk health monitoring and `notify-failure@` webhook alerting for failed systemd units.
- `csumpi-backup.nix` — Automated daily off-site backup pull over Tailscale.
- `hardware-configuration.nix` — ext4 `/` and `/mnt/khdd` (`noatime`), vfat `/boot`, 8 GiB swapfile + zramSwap, AMD microcode.
- `configs/docker-compose.yaml` — Containerized media and cloud stack.

## System & Custom Units (`default.nix`)

- **Boot, Power & GC**: GRUB EFI (`useOSProber = false`), `amd_pstate=active`, `powersave` CPU governor, ZRAM VM sysctls (`vm.page-cluster = 0`, `vm.swappiness = 100`), TPM2 disabled, and 14-day Nix store garbage collection (`--delete-older-than 14d`).
- **Firewall**: Opens TCP `443`, `631`, `8123`, `21063-21070` (HomeKit Bridge), `26000`, `16000`, `10809`, `3260`, `12049`, `10445` and UDP `67`, `68`, `69`, `4011`. Restricts Glances TCP `61208` to `tailscale0`.
- **User `mate`**: Uses `fish`, `linger = true`, and belongs to `networkmanager`, `wheel`, `docker`, and `www-data` (`gid = 33`).
- **Systemd System Services/Timers**:
  - `glances-manual` — Runs Glances web monitor as `mate` on port `61208` (`--time 5`, reachable over Tailscale).
  - `rclone-sync` — Daily timer running as `mate` to sync `GDrive101:/onyx` to `BMEOffice:/onyx` (with `notify-failure@` alerting).
  - `dynadotdns` — Runs `/home/mate/randomfiles/ddclient/update.sh` every 5 minutes to update Dynadot DDNS for `hl.kmate.org` (with `notify-failure@` alerting).
  - `dynadotcert` — Monthly timer running `/home/mate/randomfiles/scripts/certcurl.sh`, reloading Nginx on success (with `notify-failure@` alerting).
  - `set_fb_blank_1` — Blanks framebuffer `/sys/class/graphics/fb0/blank` at boot.
  - `battery-charge-limit` — Caps laptop battery charge at 60% (`charge_control_end_threshold` or Lenovo `conservation_mode`) for 24/7 AC operation.

## Alerts & Disk Monitoring (`alerts.nix`)

- **Webhook notifications**: `notify-failure@<unit>.service` sends the last 25 journal lines to the webhook URL stored in `/etc/homelab/notify-webhook` (supports ntfy, Discord, and Telegram Bot API; silently skips if the file is absent).
- **SMART monitoring (`smartd`)**: Autodetects disks with daily short self-tests (`02:00`), weekly Saturday long tests (`03:00`), temperature warnings (`45°C`/`55°C`), and webhook alerts via the same `/etc/homelab/notify-webhook` file.

## Network & Storage Services (`services.nix`)

- **Core**: Enables Docker (with weekly `autoPrune` and `json-file` log rotation: `10m` x `3`), `vscode-server`, `earlyoom`, `fstrim`, and `logind` (`HandleLidSwitch = "ignore"`).
- **Fail2ban**: Progressive ban times starting at `1h`, ignoring LAN (`192.168.0.0/16`) and Tailscale (`100.64.0.0/10`), with active `nginx-limit-req` (systemd journal) and `nginx-botsearch` (`/var/log/nginx/access.log`) jails.
- **Printing**: CUPS listening on `*:631` with web interface, shared printers, Tailscale `ServerAlias` (`homelab.tailba7efc.ts.net`, `*.ts.net`), and Epson/Gutenprint drivers, advertised via Avahi AirPrint.
- **Nginx Reverse Proxy**: Enables `recommendedOptimisation`, `recommendedGzipSettings`, `recommendedProxySettings`, and `recommendedTlsSettings`, enforces TLS (`/var/ssl/fullchain.pem`, `/var/ssl/privkey.key`), per-IP connection and request rate limits (`limit_conn addr`, `limit_req zone=req_limit`, HTTP `429`), drops matching bad user-agents (`444`), and rejects unknown/direct-IP hosts via a catch-all default vhost (`rejectSSL = true`, `return 444`):
  - `nextcloud.kmate.org` -> `127.0.0.1:11000` (WebSockets enabled, `5G` max body, buffering/request buffering disabled, bad-bot & rate-limit filtering).
  - `hl.kmate.org`:
    - `/` -> `444`
    - `/jellyfin` -> `127.0.0.1:8096` (WebSockets enabled, `proxy_buffering off`)
    - `/seerr` -> `127.0.0.1:5055` (rewrites and sub-filters `/seerr` subpath on text/script/JSON/manifest types)
    - `/films` -> `127.0.0.1:7777` (`12G` max body, `proxy_request_buffering off`)
- **Samba**: Shares `/mnt/khdd` as `public` (with `samba-wsdd`), enforces `SMB3` minimum with `sendfile` and async I/O enabled, restricted to `192.168.0.*`, `192.168.1.*`, and `127.0.0.1`. Guest access is read-only; authenticated user `mate` has write access.

## Off-Site Backups (`csumpi-backup.nix`)

- `csumpi-backup-pull` runs daily at `05:00` (`Europe/Budapest`) via `systemd.timers` (with `notify-failure@` alerting).
- Pulls `/var/backup/csumpi/` from `ubuntu@oraclevpn` (Tailscale) over SSH (`/root/.ssh/csumpi-backup`) using `rsync --link-dest` into `/var/lib/csumpi-backup/<timestamp>`.
- Verifies that `db/data-*.db.gz` exists before promoting the snapshot and retains the newest 8 snapshots.

## Docker Stack (`configs/docker-compose.yaml`)

Defines memory-limited services with `TZ=Europe/Budapest` for `syncthing` (`8384`), `openspeedtest` (`3000`/`3001`), `qbittorrent` (`8080`), `iventoy` (host network), `jellyfin` (`127.0.0.1:8096`, `/dev/dri/renderD128`, `2G` `tmpfs` on `/cache/transcodes`), `prowlarr` (`9696`), `sonarr` (`8989`), `radarr` (`7878`), `byparr` (internal Compose network only, `http://byparr:8191`), `bazarr` (`6767`), `seerr` (`127.0.0.1:5055`), `nextcloud-aio-mastercontainer` (`8090`, Apache on `127.0.0.1:11000`), and `homeassistant` (host network, `:8123` + HomeKit Bridge).
