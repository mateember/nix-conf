{pkgs, ...}: {
  # ---- 1. Helyi Mosquitto MQTT bróker (LAN + Tailscale) ---------------------
  services.mosquitto = {
    enable = true;
    persistence = true;
    settings = {
      # SD-kártya kímélés: ritkított perzisztencia-mentés
      autosave_interval = 1800;
      autosave_on_changes = false;
    };
    listeners = [
      {
        address = "0.0.0.0";
        port = 1883;
        settings.allow_anonymous = false;
        users = {
          nyaralo_z2m = {
            passwordFile = "/etc/nyaralo-secrets/mqtt-z2m";
            acl = ["readwrite #"];
          };
          nyaralo_controller = {
            passwordFile = "/etc/nyaralo-secrets/mqtt-controller";
            acl = ["readwrite #"];
          };
          nyaralo_boiler = {
            passwordFile = "/etc/nyaralo-secrets/mqtt-boiler";
            acl = ["readwrite #"];
          };
          nyaralo_bridge = {
            passwordFile = "/etc/nyaralo-secrets/mqtt-bridge";
            acl = ["readwrite #"];
          };
        };
      }
    ];
  };

  # Első booton (mielőtt lefutna a `sudo nyaralo-init-secrets`) ne omoljon össze ciklusban
  systemd.services.mosquitto.unitConfig.ConditionPathExists = "/etc/nyaralo-secrets/mqtt-z2m";

  # ---- 2. Zigbee2MQTT (2.14.4 natív NixOS 26.11 csomag, Dongle-LMG21) -------
  services.zigbee2mqtt = {
    enable = true;
    settings = {
      version = 5;
      homeassistant = {
        enabled = true;
        discovery_topic = "homeassistant";
      };
      frontend = {
        enabled = true;
        port = 8080;
      };
      mqtt = {
        base_topic = "nyaralo_z2m";
        server = "mqtt://127.0.0.1:1883";
        user = "nyaralo_z2m";
        # A jelszó az `/etc/nyaralo-secrets/z2m.env` fájlból érkezik (`ZIGBEE2MQTT_CONFIG_MQTT_PASSWORD`)
      };
      serial = {
        port = "/dev/serial/by-id/usb-SONOFF_SONOFF_Dongle_Lite_MG21_a8931777e2a2ef118303946661ce3355-if00-port0";
        adapter = "ember";
      };
      advanced = {
        # 25-ös csatorna: minimális interferencia a 2,4 GHz-es Wi-Fi-vel (első párosítás előtt fixálva!)
        channel = 25;
        # A `network_key` fixen a `/etc/nyaralo-secrets/z2m.env`-ből jön (`ZIGBEE2MQTT_CONFIG_ADVANCED_NETWORK_KEY`),
        # hogy NixOS rebuild / restart után se generáljon újat!
        log_level = "warning";
        log_output = ["console"];
        last_seen = "ISO_8601";
      };
      availability = {
        enabled = true;
        active.timeout = 10;
        passive.timeout = 1500;
      };
      # Az utolsó TRV állapotok megőrzése (retained): Pi újraindulás / deploy után a fűtésvezérlő
      # azonnal megkapja a hőfokokat, nem kell akár 1 órát várni az elemes TRV következő riportjára!
      device_options = {
        retain = true;
      };
    };
  };

  systemd.services.zigbee2mqtt = {
    after = ["mosquitto.service"];
    wants = ["mosquitto.service"];
    unitConfig.ConditionPathExists = "/etc/nyaralo-secrets/z2m.env";
    serviceConfig = {
      EnvironmentFile = "/etc/nyaralo-secrets/z2m.env";
      SupplementaryGroups = ["dialout"];
      DeviceAllow = ["/dev/ttyUSB0 rw"];
    };
  };

  # ---- 3. Python fűtésvezérlő + beépített magyar vész-Web UI ----------------
  services.nyaralo-heating = {
    enable = true;
    openFirewall = true;
    webPort = 8099;
    mqttHost = "127.0.0.1";
    mqttPort = 1883;
    mqttUser = "nyaralo_controller";
    environmentFile = "/etc/nyaralo-secrets/heating-controller.env";

    settings = {
      mqtt = {
        z2m_base_topic = "nyaralo_z2m";
        boiler_topic_prefix = "nyaralo_boiler";
        heating_topic_prefix = "nyaralo_heating";
        discovery_prefix = "homeassistant";
      };
      heating = {
        frost_temp = 7.0;
        default_active_temp = 21.0;
        min_target_temp = 5.0;
        max_target_temp = 28.0;
        flow_temp_min = 35.0;
        flow_temp_max = 60.0;
        hysteresis_on = 0.3;
        hysteresis_off = -0.1;
        valve_demand_on = 15;
        valve_demand_off = 5;
        min_on_seconds = 480;
        min_off_seconds = 300;
        heartbeat_interval_seconds = 60;
        dhw_in_frost_mode = false;
        trv_stale_seconds = 7200;
        # Pi-oldali vész-fagyvédelem az ESP32 DS18B20 vészhőmérő alapján (ha minden TRV offline/lemerült)
        backup_frost_on_temp = 6.5;
        backup_frost_off_temp = 8.0;
        backup_frost_flow_temp = 40.0;
        backup_temp_stale_seconds = 300;
      };
      # Kiinduló 3 földszint + 3 emelet zóna (a pontos szobaneveket később itt frissítheted!)
      rooms = [
        {
          device = "trv_fsz_1";
          name = "Nappali (fsz. 1)";
          zone = "ground";
          default_temp = 21.5;
        }
        {
          device = "trv_fsz_2";
          name = "Földszint szoba 2";
          zone = "ground";
          default_temp = 20.5;
        }
        {
          device = "trv_fsz_3";
          name = "Földszint szoba 3";
          zone = "ground";
          default_temp = 20.0;
        }
        {
          device = "trv_em_1";
          name = "Emelet szoba 1";
          zone = "upstairs";
          default_temp = 20.0;
        }
        {
          device = "trv_em_2";
          name = "Emelet szoba 2";
          zone = "upstairs";
          default_temp = 20.0;
        }
        {
          device = "trv_em_3";
          name = "Emelet szoba 3";
          zone = "upstairs";
          default_temp = 19.5;
        }
      ];
    };
  };

  systemd.services.nyaralo-heating.unitConfig.ConditionPathExists = "/etc/nyaralo-secrets/heating-controller.env";

  # ---- 4. Helyi mDNS TCP proxy az ESP32 Web UI-hoz (tailscale serve :8443 -> 127.0.0.1:8088)
  # A `tailscaled` (Go DNS) nem oldja fel az mDNS `.local` neveket, a `socat` (glibc nss-mdns4) viszont
  # minden új kapcsolatnál élőben feloldja a `nyaralo-boiler.local` címet, így DHCP IP-váltáskor is működik.
  systemd.services.nyaralo-boiler-proxy = {
    description = "Local mDNS TCP proxy to ESP32 boiler web UI (nyaralo-boiler.local:80)";
    wantedBy = ["multi-user.target"];
    after = ["network-online.target" "avahi-daemon.service"];
    wants = ["network-online.target" "avahi-daemon.service"];
    serviceConfig = {
      ExecStart = "${pkgs.socat}/bin/socat TCP4-LISTEN:8088,bind=127.0.0.1,reuseaddr,fork TCP4:nyaralo-boiler.local:80";
      DynamicUser = true;
      Restart = "always";
      RestartSec = "5s";

      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
    };
  };
}
