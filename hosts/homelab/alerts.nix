# Shared alerting for homelab:
#   - `notify-failure@<unit>.service` for systemd `onFailure` hooks
#   - `services.smartd` disk health monitoring & self-tests
#
# One-time setup on homelab (as root):
#   install -d -m 0700 /etc/homelab
#   printf '%s\n' '<webhook-url>' > /etc/homelab/notify-webhook
#   chmod 600 /etc/homelab/notify-webhook
#
# Supported webhook URL formats:
#   - ntfy (e.g. https://ntfy.sh/<secret-topic>)
#   - Discord (https://discord.com/api/webhooks/<id>/<token>)
#   - Telegram Bot API (https://api.telegram.org/bot<token>/sendMessage?chat_id=<id>)
#
# Test manually:
#   sudo systemctl start notify-failure@csumpi-backup-pull.service
{pkgs, ...}: let
  webhookFile = "/etc/homelab/notify-webhook";

  homelabNotify = pkgs.writeShellScript "homelab-notify" ''
    set -euo pipefail

    title="''${1:-homelab alert}"
    body="''${2:-}"

    if [ ! -s "${webhookFile}" ]; then
      echo "homelab-notify: ${webhookFile} not configured; skipping alert: $title" >&2
      exit 0
    fi

    url="$(${pkgs.coreutils}/bin/head -n 1 "${webhookFile}" | ${pkgs.coreutils}/bin/tr -d '\r\n')"
    if [ -z "$url" ]; then
      exit 0
    fi

    case "$url" in
      https://discord.com/api/webhooks/*|https://discordapp.com/api/webhooks/*)
        # Discord caps message content at 2000 chars
        msg="$(printf '**[homelab] %s**\n```\n%s\n```' "$title" "$body" | ${pkgs.coreutils}/bin/head -c 1950)"
        payload="$(${pkgs.jq}/bin/jq -nc --arg content "$msg" '{content: $content}')"
        ${pkgs.curl}/bin/curl -fsS --max-time 15 -X POST \
          -H "Content-Type: application/json" \
          -d "$payload" \
          "$url" >/dev/null
        ;;
      https://api.telegram.org/bot*)
        msg="$(printf '[homelab] %s\n\n%s' "$title" "$body" | ${pkgs.coreutils}/bin/head -c 3800)"
        ${pkgs.curl}/bin/curl -fsS --max-time 15 -X POST \
          --data-urlencode "text=$msg" \
          "$url" >/dev/null
        ;;
      *)
        # ntfy.sh or generic HTTP POST webhook
        ${pkgs.curl}/bin/curl -fsS --max-time 15 -X POST \
          -H "Title: [homelab] $title" \
          -H "Priority: high" \
          -H "Tags: warning,server" \
          --data-binary "$body" \
          "$url" >/dev/null
        ;;
    esac
  '';

  smartdWebhook = pkgs.writeShellScript "smartd-webhook" ''
    set -euo pipefail
    device="''${SMARTD_DEVICESTRING:-unknown disk}"
    msg="''${SMARTD_FULLMESSAGE:-''${SMARTD_MESSAGE:-SMART event detected}}"
    exec ${homelabNotify} "SMART alert: $device" "$msg"
  '';
in {
  services.smartd = {
    enable = true;
    autodetect = true;
    # -a: monitor all attributes; -o on / -S on: offline testing & autosave;
    # -n standby,q: skip spun-down drives quietly;
    # -s: daily short self-test at 02:00, weekly Saturday long test at 03:00;
    # -W 4,45,55: log 4C diffs, warn at 45C, critical at 55C.
    defaults.monitored = "-a -o on -S on -n standby,q -s (S/../.././02|L/../../6/03) -W 4,45,55";
    notifications = {
      wall.enable = false;
      mail = {
        enable = true;
        recipient = "homelab";
        mailer = "${smartdWebhook}";
      };
    };
  };

  systemd.services."notify-failure@" = {
    description = "Send webhook alert when %i fails";
    after = ["network-online.target"];
    wants = ["network-online.target"];
    serviceConfig = {
      Type = "oneshot";
      ExecStart =
        pkgs.writeShellScript "notify-failure" ''
          set -euo pipefail
          unit="$1"
          logs="$(${pkgs.systemd}/bin/journalctl -u "$unit" -n 25 --no-pager --output=short-iso 2>&1 || true)"
          exec ${homelabNotify} "Unit failed: $unit" "$logs"
        ''
        + " %i";
    };
  };
}
