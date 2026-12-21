{
  lib,
  pkgs,
  ...
}: let
  # Állítsd `true`-ra, miután a nyaralóban stabilan Etherneten (`eth0`) megy a Pi,
  # hogy a beépített 2,4 GHz Wi-Fi rádió ne zavarja a Zigbee dongle-t!
  disableWifi = false;

  nyaraloInitSecrets = pkgs.writeShellApplication {
    name = "nyaralo-init-secrets";
    runtimeInputs = [pkgs.coreutils pkgs.python3];
    text = ''
      set -euo pipefail

      if [[ "$(id -u)" -ne 0 ]]; then
        echo "Futtasd rootként: sudo nyaralo-init-secrets" >&2
        exit 1
      fi

      SECRET_DIR="/etc/nyaralo-secrets"
      mkdir -p "$SECRET_DIR"
      chmod 700 "$SECRET_DIR"

      echo "=== Nyaraló Pi MQTT és Zigbee titkok inicializálása ($SECRET_DIR) ==="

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

      PW_Z2M="$(ask_password "nyaralo_z2m")"
      PW_CTRL="$(ask_password "nyaralo_controller")"
      PW_BOILER="$(ask_password "nyaralo_boiler")"
      PW_BRIDGE="$(ask_password "nyaralo_bridge")"

      printf '%s\n' "$PW_Z2M" > "$SECRET_DIR/mqtt-z2m"
      printf '%s\n' "$PW_CTRL" > "$SECRET_DIR/mqtt-controller"
      printf '%s\n' "$PW_BOILER" > "$SECRET_DIR/mqtt-boiler"
      printf '%s\n' "$PW_BRIDGE" > "$SECRET_DIR/mqtt-bridge"

      # Meglévő Zigbee network_key megőrzése (hogy újrafuttatás se törölje a párosításokat!)
      EXISTING_KEY=""
      if [[ -f "$SECRET_DIR/z2m.env" ]]; then
        EXISTING_KEY="$(grep -E '^ZIGBEE2MQTT_CONFIG_ADVANCED_NETWORK_KEY=' "$SECRET_DIR/z2m.env" | cut -d= -f2- || true)"
      fi
      if [[ -z "$EXISTING_KEY" ]]; then
        EXISTING_KEY="$(python3 -c 'import secrets, json; print(json.dumps([secrets.randbelow(256) for _ in range(16)]))')"
        echo "Új 16 bájtos Zigbee network_key generálva."
      else
        echo "Meglévő Zigbee network_key megtartva."
      fi

      cat > "$SECRET_DIR/z2m.env" <<EOF
      ZIGBEE2MQTT_CONFIG_MQTT_PASSWORD=$PW_Z2M
      ZIGBEE2MQTT_CONFIG_ADVANCED_NETWORK_KEY=$EXISTING_KEY
      EOF

      cat > "$SECRET_DIR/heating-controller.env" <<EOF
      MQTT_PASSWORD=$PW_CTRL
      EOF

      chmod 600 "$SECRET_DIR"/*
      chown root:root "$SECRET_DIR"/*

      echo ""
      echo "Titkok elmentve ide: $SECRET_DIR"
      echo "Szolgáltatások indítása..."
      systemctl restart mosquitto.service
      systemctl restart zigbee2mqtt.service
      systemctl restart nyaralo-heating.service
      systemctl --no-pager status mosquitto.service zigbee2mqtt.service nyaralo-heating.service || true
    '';
  };
in {
  imports = [
    ./heating.nix
    ./services.nix
    ./alerts.nix
  ];

  # ---- Nix & SD-kártya kímélés (Pi 3B+ 1 GB RAM) ----------------------------
  nix = {
    settings = {
      experimental-features = ["nix-command" "flakes"];
      allowed-users = ["mate"];
      trusted-users = ["root" "mate"];
      auto-optimise-store = false; # SD-kártya és RAM kímélés (távolról deployolunk)
    };
    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 7d";
    };
  };

  nixpkgs.config.allowUnfree = true;

  # RAM-alapú swap + OOM védelem az 1 GB RAM-os Pi 3B+-hoz
  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };
  services.earlyoom.enable = true;

  # Naplózás kizárólag RAM-ba (microSD kímélése)
  services.journald.settings.Journal = {
    Storage = "volatile";
    RuntimeMaxUse = "32M";
  };

  # ---- Bootloader, Kernel & Pi 3B+ hardver ----------------------------------
  boot = {
    loader = {
      grub.enable = false;
      generic-extlinux-compatible.enable = true;
    };
    consoleLogLevel = 3;
    # Pi 3B+ Broadcom hardveres watchdog modul (kernel-lefagyásnál 14 mp után automatikus reset)
    kernelModules = ["bcm2835_wdt"];
    # Pi 3B+ BCM43455 + Linux 6.18 / iwd fix:
    # - 0x0002000 (BRCMF_FEAT_FWSUP): hibás firmware 4-way handshake offload tiltása
    # - 0x0080000 (BRCMF_FEAT_SAE): hibás firmware WPA3-SAE offload tiltása
    # - 0x2000000 (BRCMF_FEAT_SAE_EXT): hibás SAE EXTERNAL_AUTH tiltása (különben WPA2/WPA3 transition routeren status 1 / beragadt scan)
    kernelParams = [
      "brcmfmac.feature_disable=0x2082000"
      "brcmfmac.roamoff=1"
    ];
    # Magyar Wi-Fi régió az 5 GHz-es csatornákhoz otthoni dry-run alatt + brcmfmac fix
    extraModprobeConfig = ''
      options cfg80211 ieee80211_regdom=HU
      options brcmfmac feature_disable=0x2082000 roamoff=1
    '';
    blacklistedKernelModules = lib.optionals disableWifi [
      "brcmfmac"
      "brcmutil"
    ];
  };

  # Pi 3B+ hardveres watchdog (a BCM2835 chip max 15 mp-es időzítőt támogat!)
  systemd.settings.Manager = {
    RuntimeWatchdogSec = "14s";
    RebootWatchdogSec = "2min";
  };

  hardware.enableRedistributableFirmware = true;

  fileSystems."/" = lib.mkDefault {
    device = "/dev/disk/by-label/NIXOS_SD";
    fsType = "ext4";
    options = ["noatime"];
  };

  # ---- Hálózat, mDNS (`nyaralo-pi.local`), SSH, Tailscale -------------------
  networking = {
    hostName = "nyaralo-pi";
    networkmanager = {
      enable = true;
      wifi = {
        backend = "iwd";
        scanRandMacAddress = false;
        powersave = false;
      };
    };

    firewall = {
      enable = true;
      allowPing = true;
      # 22: SSH, 1883: helyi MQTT (ESP32 + otthoni Mosquitto Bridge), 8080: Z2M UI, 8099: vész-Web UI
      allowedTCPPorts = [22 1883 8080 8099];
    };
  };

  services = {
    openssh = {
      enable = true;
      settings = {
        PermitRootLogin = "no";
        PasswordAuthentication = true;
      };
    };

    avahi = {
      enable = true;
      nssmdns4 = true;
      openFirewall = true;
      settings.publish = {
        disable-publishing = false;
        publish-addresses = true;
        publish-domain = true;
      };
    };

    tailscale = {
      enable = true;
      openFirewall = true;
      # Tailscale Subnet Router előkészítés (IP forwarding + rpfilter) – a nyaralóban
      # `sudo tailscale set --advertise-routes=192.168.X.0/24` paranccsal aktiválható
      useRoutingFeatures = "server";
    };
  };

  # ---- Időzóna, lokalizáció, felhasználó ------------------------------------
  time.timeZone = "Europe/Budapest";
  i18n.defaultLocale = "en_US.UTF-8";
  console.keyMap = "hu";

  users = {
    groups.mate = {
      name = "mate";
      gid = 1000;
    };
    users.mate = {
      isNormalUser = true;
      description = "Máté Tamás Kiss";
      group = "mate";
      extraGroups = ["wheel" "networkmanager" "dialout"];
      # Első belépéshez alapértelmezett jelszó (első SSH belépés után változtasd meg `passwd`-del!)
      initialPassword = "changeme";
    };
  };

  security.sudo.wheelNeedsPassword = true;

  environment.systemPackages = with pkgs; [
    vim
    git
    htop
    usbutils
    iw
    mosquitto # `mosquitto_sub` / `mosquitto_pub` helyi diagnosztikához
    nyaraloInitSecrets
  ];

  system.stateVersion = "26.11";
}
