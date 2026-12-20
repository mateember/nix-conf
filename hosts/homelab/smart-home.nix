{
  lib,
  pkgs,
  ...
}: let
  mosquittoLibDir = "${lib.getLib pkgs.mosquitto}/lib";

  # Egyedi mosquitto.conf `per_listener_settings true` NÉLKÜL!
  # A NixOS beépített `services.mosquitto` modulja fixen beírja a `per_listener_settings true` sort,
  # ami Mosquitto 2.1.4 alatt megakadályozza a bridge -> listener üzenetkézbesítést.
  mosquittoConf = pkgs.writeText "homelab-mosquitto.conf" ''
    persistence true
    persistence_location /var/lib/mosquitto/
    log_dest stderr
    log_type error
    log_type warning
    log_type notice
    connection_messages true

    listener 1883 127.0.0.1
    allow_anonymous false
    plugin ${mosquittoLibDir}/mosquitto_password_file.so
    plugin_opt_password_file /run/mosquitto/passwd

    include_dir /etc/homelab-secrets/mosquitto
  '';

  makePasswdScript = pkgs.writeShellScript "homelab-mosquitto-make-passwd" ''
    set -euo pipefail
    pw="$(tr -d '\r\n' < "$CREDENTIALS_DIRECTORY/mqtt-ha")"
    rm -f /run/mosquitto/passwd
    install -m 600 /dev/null /run/mosquitto/passwd
    ${pkgs.mosquitto}/bin/mosquitto_passwd -b /run/mosquitto/passwd homeassistant "$pw"
  '';

  homelabInitNyaraloBridge = pkgs.writeShellApplication {
    name = "homelab-init-nyaralo-bridge";
    runtimeInputs = [pkgs.coreutils];
    text = ''
      set -euo pipefail

      if [[ "$(id -u)" -ne 0 ]]; then
        echo "Futtasd rootként: sudo homelab-init-nyaralo-bridge" >&2
        exit 1
      fi

      SECRET_DIR="/etc/homelab-secrets"
      MOSQ_DIR="$SECRET_DIR/mosquitto"
      mkdir -p "$MOSQ_DIR"

      echo "=== Homelab Mosquitto + Nyaraló Pi Bridge inicializálása ==="

      ask_password() {
        local label="$1"
        local pw=""
        local pw2=""
        while true; do
          read -r -s -p "Jelszó ($label): " pw
          echo "" >&2
          read -r -s -p "Jelszó újra ($label): " pw2
          echo "" >&2
          if [[ -z "$pw" ]]; then
            echo "A jelszó nem lehet üres!" >&2
          elif [[ "$pw" != "$pw2" ]]; then
            echo "A két jelszó nem egyezik, próbáld újra!" >&2
          else
            printf '%s' "$pw"
            return 0
          fi
        done
      }

      read -r -p "Nyaraló Pi Tailscale IP [100.83.209.76]: " PI_IP
      PI_IP="''${PI_IP:-100.83.209.76}"

      echo ""
      echo "1) Helyi Home Assistant -> Homelab Mosquitto (127.0.0.1:1883) fiók:"
      PW_HA="$(ask_password "homeassistant")"

      echo ""
      echo "2) A nyaralós Pi-n létrehozott nyaralo_bridge fiók jelszava:"
      PW_BRIDGE="$(ask_password "nyaralo_bridge")"

      printf '%s\n' "$PW_HA" > "$SECRET_DIR/mqtt-ha"

      cat > "$MOSQ_DIR/nyaralo-bridge.conf" <<EOF
      connection nyaralo-pi-bridge
      address ''${PI_IP}:1883
      remote_username nyaralo_bridge
      remote_password ''${PW_BRIDGE}
      remote_clientid homelab_mosquitto_bridge

      # MQTT v5.0 + try_private true: élőben továbbított üzeneteknél is megőrzi a retain flaget,
      # így a homelab HA újraindulása után is mindig a legfrissebb üzemmódot látja!
      bridge_protocol_version mqttv50
      cleansession true
      try_private true
      notifications false
      restart_timeout 10
      keepalive_interval 30

      # Home Assistant MQTT Discovery egyirányúan (nyaraló Pi -> homelab) – nincs bridge-hurok!
      topic homeassistant/# in 1

      # Nyaraló állapotok és parancsok kétirányúan, dedikált névterekben
      topic nyaralo_z2m/# both 1
      topic nyaralo_boiler/# both 1
      topic nyaralo_heating/# both 1
      EOF

      chown root:mosquitto "$SECRET_DIR" "$MOSQ_DIR" "$MOSQ_DIR/nyaralo-bridge.conf"
      chmod 750 "$SECRET_DIR" "$MOSQ_DIR"
      chmod 640 "$MOSQ_DIR/nyaralo-bridge.conf"

      chown root:root "$SECRET_DIR/mqtt-ha"
      chmod 600 "$SECRET_DIR/mqtt-ha"

      echo ""
      echo "Konfig elmentve, Mosquitto indítása..."
      systemctl restart mosquitto.service
      sleep 2
      systemctl --no-pager status mosquitto.service || true
      echo ""
      echo "Legutóbbi bridge logok:"
      journalctl -u mosquitto.service -n 15 --no-pager || true
    '';
  };
in {
  # ---- Otthoni Mosquitto bróker + Tailscale Bridge a nyaralós Pi felé -------
  users.groups.mosquitto = {};
  users.users.mosquitto = {
    isSystemUser = true;
    group = "mosquitto";
    home = "/var/lib/mosquitto";
  };

  systemd.services.mosquitto = {
    description = "Mosquitto MQTT Broker (Homelab + Nyaraló Bridge)";
    wantedBy = ["multi-user.target"];
    after = ["network.target" "tailscaled.service"];
    wants = ["network.target" "tailscaled.service"];
    unitConfig.ConditionPathExists = "/etc/homelab-secrets/mqtt-ha";

    serviceConfig = {
      Type = "notify";
      NotifyAccess = "main";
      User = "mosquitto";
      Group = "mosquitto";
      StateDirectory = "mosquitto";
      StateDirectoryMode = "0700";
      RuntimeDirectory = "mosquitto";
      RuntimeDirectoryMode = "0700";
      WorkingDirectory = "/var/lib/mosquitto";
      LoadCredential = ["mqtt-ha:/etc/homelab-secrets/mqtt-ha"];
      ExecStartPre = makePasswdScript;
      ExecStart = "${pkgs.mosquitto}/bin/mosquitto -c ${mosquittoConf}";
      ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
      Restart = "on-failure";
      RestartSec = "5s";

      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
    };
  };

  # ---- Tűzfal portok: Home Assistant (8123) + Apple HomeKit Bridge (21063-21070)
  # (UDP 5353 mDNS már nyitva van a `services.avahi.openFirewall = true` miatt)
  networking.firewall = {
    allowedTCPPorts = [8123];
    allowedTCPPortRanges = [
      {
        from = 21063;
        to = 21070;
      }
    ];
  };

  environment.systemPackages = [
    pkgs.mosquitto
    homelabInitNyaraloBridge
  ];
}
