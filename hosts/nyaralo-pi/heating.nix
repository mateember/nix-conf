{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.nyaralo-heating;
  format = pkgs.formats.yaml {};
  pythonEnv = pkgs.python3.withPackages (ps: [
    ps.paho-mqtt
    ps.aiohttp
    ps.pyyaml
  ]);

  heatingControllerPkg = pkgs.stdenvNoCC.mkDerivation {
    pname = "nyaralo-heating-controller";
    version = "0.1.0";
    src = ./heating-controller;

    dontBuild = true;

    installPhase = ''
      runHook preInstall
      mkdir -p $out/lib/nyaralo-heating-controller $out/bin
      cp -r app $out/lib/nyaralo-heating-controller/
      cp config.yaml.example $out/lib/nyaralo-heating-controller/

      cat > $out/bin/nyaralo-heating-controller <<EOF
      #!${pkgs.runtimeShell}
      export PYTHONPATH="$out/lib/nyaralo-heating-controller''${PYTHONPATH:+:\$PYTHONPATH}"
      exec ${pythonEnv}/bin/python -m app.main "\$@"
      EOF
      chmod +x $out/bin/nyaralo-heating-controller
      runHook postInstall
    '';

    meta = {
      description = "Local-first smart heating controller and emergency Web UI for Raspberry Pi 3B+";
      mainProgram = "nyaralo-heating-controller";
    };
  };

  generatedConfig = format.generate "nyaralo-heating-config.yaml" cfg.settings;
  effectiveConfig =
    if cfg.configFile != null
    then cfg.configFile
    else generatedConfig;
in {
  options.services.nyaralo-heating = {
    enable = lib.mkEnableOption "Nyaraló local-first Python fűtésvezérlő és vész-Web UI";

    package = lib.mkOption {
      type = lib.types.package;
      default = heatingControllerPkg;
      description = "A nyaralo-heating-controller csomag.";
    };

    configFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Opcionális külső YAML konfig fájl (ha null, a `settings` attribútumból generálódik).";
    };

    settings = lib.mkOption {
      type = format.type;
      default = {};
      description = "Deklaratív `config.yaml` tartalom a fűtésvezérlőhöz.";
    };

    environmentFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Titkokat tartalmazó env fájl (pl. MQTT_PASSWORD=...), nem kerül a /nix/store-ba.";
    };

    mqttHost = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Helyi Mosquitto bróker címe.";
    };

    mqttPort = lib.mkOption {
      type = lib.types.port;
      default = 1883;
      description = "Helyi Mosquitto bróker portja.";
    };

    mqttUser = lib.mkOption {
      type = lib.types.str;
      default = "nyaralo_controller";
      description = "MQTT felhasználónév.";
    };

    webPort = lib.mkOption {
      type = lib.types.port;
      default = 8099;
      description = "A beépített magyar vész-Web UI HTTP portja.";
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Megnyissa-e a vész-Web UI portját a tűzfalon (LAN eléréshez).";
    };
  };

  config = lib.mkIf cfg.enable {
    networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall [cfg.webPort];

    systemd.services.nyaralo-heating = {
      description = "Nyaraló fűtésvezérlő és vész-Web UI";
      wantedBy = ["multi-user.target"];
      after = ["network-online.target" "mosquitto.service"];
      wants = ["network-online.target" "mosquitto.service"];

      environment = {
        CONFIG_PATH = toString effectiveConfig;
        STATE_PATH = "/var/lib/nyaralo-heating/state.json";
        MQTT_HOST = cfg.mqttHost;
        MQTT_PORT = toString cfg.mqttPort;
        MQTT_USER = cfg.mqttUser;
        WEB_PORT = toString cfg.webPort;
      };

      serviceConfig = {
        ExecStart = lib.getExe cfg.package;
        DynamicUser = true;
        StateDirectory = "nyaralo-heating";
        StateDirectoryMode = "0700";
        EnvironmentFile = lib.mkIf (cfg.environmentFile != null) cfg.environmentFile;
        Restart = "always";
        RestartSec = "5s";

        # Systemd hardening
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
      };
    };
  };
}
