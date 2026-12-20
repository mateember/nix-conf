{pkgs, ...}: let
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
      local_username homeassistant
      local_password ''${PW_HA}

      bridge_protocol_version mqttv311
      cleansession true
      try_private false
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
  services.mosquitto = {
    enable = true;
    persistence = true;
    includeDirs = ["/etc/homelab-secrets/mosquitto"];
    listeners = [
      {
        address = "127.0.0.1";
        port = 1883;
        settings.allow_anonymous = false;
        users = {
          homeassistant = {
            passwordFile = "/etc/homelab-secrets/mqtt-ha";
            acl = ["readwrite #"];
          };
        };
      }
    ];
  };

  systemd.services.mosquitto = {
    after = ["tailscaled.service"];
    wants = ["tailscaled.service"];
    unitConfig.ConditionPathExists = "/etc/homelab-secrets/mqtt-ha";
  };

  # ---- Tűzfal portok: Home Assistant (8123) + Apple HomeKit Bridge ----------
  # (UDP 5353 mDNS már nyitva van a `services.avahi.openFirewall = true` miatt)
  networking.firewall.allowedTCPPorts = [8123 21063 21065];

  environment.systemPackages = [
    pkgs.mosquitto
    homelabInitNyaraloBridge
  ];
}
