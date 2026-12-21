# Riasztások a nyaralós Pi 3B+-hoz (`homelab/alerts.nix` mintájára):
#   - `notify-failure@<unit>.service` webhook értesítés, ha leállna a mosquitto, zigbee2mqtt vagy nyaralo-heating
#
# Egyszeri beállítás a Pi-n (rootként, nem kerül /nix/store-ba!):
#   sudo sh -c 'printf "%s\n" "<WEBHOOK_URL>" > /etc/nyaralo-secrets/notify-webhook && chmod 600 /etc/nyaralo-secrets/notify-webhook'
#
# Támogatott webhook formátumok:
#   - ntfy.sh:  https://ntfy.sh/<titkos-topic-nev>
#   - Discord:  https://discord.com/api/webhooks/<id>/<token>
#   - Telegram: https://api.telegram.org/bot<token>/sendMessage?chat_id=<id>
#
# Kézi teszt:
#   sudo systemctl start notify-failure@nyaralo-heating.service
{pkgs, ...}: let
  webhookFile = "/etc/nyaralo-secrets/notify-webhook";

  nyaraloNotify = pkgs.writeShellScript "nyaralo-notify" ''
    set -euo pipefail

    title="''${1:-nyaralo-pi alert}"
    body="''${2:-}"

    if [ ! -s "${webhookFile}" ]; then
      echo "nyaralo-notify: ${webhookFile} nincs beállítva; riasztás kihagyva: $title" >&2
      exit 0
    fi

    url="$(${pkgs.coreutils}/bin/head -n 1 "${webhookFile}" | ${pkgs.coreutils}/bin/tr -d '\r\n')"
    if [ -z "$url" ]; then
      exit 0
    fi

    case "$url" in
      https://discord.com/api/webhooks/*|https://discordapp.com/api/webhooks/*)
        msg="$(printf '**[nyaralo-pi] %s**\n```\n%s\n```' "$title" "$body" | ${pkgs.coreutils}/bin/head -c 1950)"
        payload="$(${pkgs.jq}/bin/jq -nc --arg content "$msg" '{content: $content}')"
        ${pkgs.curl}/bin/curl -fsS --max-time 15 -X POST \
          -H "Content-Type: application/json" \
          -d "$payload" \
          "$url" >/dev/null
        ;;
      https://api.telegram.org/bot*)
        msg="$(printf '[nyaralo-pi] %s\n\n%s' "$title" "$body" | ${pkgs.coreutils}/bin/head -c 3800)"
        ${pkgs.curl}/bin/curl -fsS --max-time 15 -X POST \
          --data-urlencode "text=$msg" \
          "$url" >/dev/null
        ;;
      *)
        # ntfy.sh vagy általános HTTP POST webhook
        ${pkgs.curl}/bin/curl -fsS --max-time 15 -X POST \
          -H "Title: [nyaralo-pi] $title" \
          -H "Priority: high" \
          -H "Tags: warning,house" \
          --data-binary "$body" \
          "$url" >/dev/null
        ;;
    esac
  '';
in {
  systemd.services = {
    "notify-failure@" = {
      description = "Webhook riasztás küldése, ha a %i szolgáltatás leáll";
      after = ["network-online.target"];
      wants = ["network-online.target"];
      serviceConfig = {
        Type = "oneshot";
        ExecStart =
          pkgs.writeShellScript "nyaralo-notify-failure" ''
            set -euo pipefail
            unit="$1"
            logs="$(${pkgs.systemd}/bin/journalctl -u "$unit" -n 25 --no-pager --output=short-iso 2>&1 || true)"
            exec ${nyaraloNotify} "Szolgáltatás hiba: $unit" "$logs"
          ''
          + " %i";
      };
    };

    mosquitto.onFailure = ["notify-failure@%n.service"];
    zigbee2mqtt.onFailure = ["notify-failure@%n.service"];
    nyaralo-heating.onFailure = ["notify-failure@%n.service"];
  };
}
