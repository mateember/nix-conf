{pkgs, ...}: {
  virtualisation.docker = {
    enable = true;
    autoPrune = {
      enable = true;
      dates = "weekly";
    };
    daemon.settings = {
      log-driver = "json-file";
      log-opts = {
        "max-size" = "10m";
        "max-file" = "3";
      };
    };
  };

  # Ensure access.log exists before fail2ban starts its file-backed Nginx jail
  systemd.tmpfiles.rules = [
    "f /var/log/nginx/access.log 0640 nginx nginx -"
  ];

  services = {
    vscode-server.enable = true;
    earlyoom.enable = true;
    fstrim.enable = true;

    fail2ban = {
      enable = true;
      bantime = "1h";
      bantime-increment.enable = true;
      ignoreIP = ["192.168.0.0/16" "100.64.0.0/10"];
      jails = {
        nginx-limit-req.settings = {
          filter = "nginx-limit-req";
          port = "http,https";
          backend = "systemd";
          journalmatch = "_SYSTEMD_UNIT=nginx.service";
          maxretry = 10;
          findtime = "10m";
        };
        nginx-botsearch.settings = {
          filter = "nginx-botsearch";
          port = "http,https";
          backend = "auto";
          logpath = "/var/log/nginx/access.log";
          maxretry = 5;
          findtime = "10m";
        };
      };
    };

    # ---- CUPS Printing & Avahi AirPrint -------------------------------------
    printing = {
      enable = true;
      listenAddresses = ["*:631"]; # Listen on all interfaces for AirPrint clients
      webInterface = true; # Enables the CUPS web management interface
      allowFrom = ["all"]; # Allow local subnet clients to submit jobs
      defaultShared = true; # Share printers by default
      browsing = false;

      extraConf = ''
        DefaultPaperSize A4
        ServerAlias homelab.tailba7efc.ts.net
        ServerAlias *.ts.net
      '';
      # Driver support for Epson EcoTank / ESC/P-R series
      drivers = with pkgs; [
        epson-escpr
        gutenprint # Helpful fallback for older/standard inkjets
        cups-filters
      ];
    };

    avahi = {
      enable = true;
      nssmdns4 = true;
      openFirewall = true; # Automatically opens UDP port 5353
      settings.publish = {
        disable-publishing = false;
        disable-user-service-publishing = false; # CUPS registers the IPP/AirPrint services here
        publish-addresses = true;
      };
    };

    # ---- Nginx Reverse Proxy & Bot Blocking ---------------------------------
    nginx = {
      enable = true;
      recommendedOptimisation = true;
      recommendedGzipSettings = true;
      recommendedProxySettings = true;
      recommendedTlsSettings = true;

      commonHttpConfig = ''
        log_format bot_logs '$remote_addr - $http_user_agent - $request';
        limit_conn_zone $binary_remote_addr zone=addr:10m;
        limit_req_zone $binary_remote_addr zone=req_limit:10m rate=20r/s;
        limit_req_status 429;
      '';

      appendHttpConfig = ''
        map $http_user_agent $bad_bot {
          default 0;
          ~*^Lynx 0; # Let Lynx go through
          libwww-perl 1;
          ~*(?i)(80legs|360Spider|Aboundex|Abonti|Acunetix|^AIBOT|^Alexibot|Alligator|AllSubmitter|Apexoo|^asterias|^attach|^BackDoorBot|^BackStreet|^BackWeb|Badass|Bandit|Baid|Baiduspider|^BatchFTP|^Bigfoot|^Black.Hole|^BlackWidow|BlackWidow|^BlowFish|Blow|^BotALot|Buddy|^BuiltBotTough|^Bullseye|^BunnySlippers|BBBike|^Cegbfeieh|^CheeseBot|^CherryPicker|^ChinaClaw|^Cogentbot|CPython|Collector|cognitiveseo|Copier|^CopyRightCheck|^cosmos|^Crescent|CSHttp|^Custo|^Demon|^Devil|^DISCo|^DIIbot|discobot|^DittoSpyder|Download.Demon|Download.Devil|Download.Wonder|^dragonfly|^Drip|^eCatch|^EasyDL|^ebingbong|^EirGrabber|^EmailCollector|^EmailSiphon|^EmailWolf|^EroCrawler|^Exabot|^Express|Extractor|^EyeNetIE|FHscan|^FHscan|^flunky|^Foobot|^FrontPage|GalaxyBot|^gotit|Grabber|^GrabNet|^Grafula|^Harvest|^HEADMasterSEO|^hloader|^HMView|^HTTrack|httrack|HTTrack|htmlparser|^humanlinks|^IlseBot|Image.Stripper|Image.Sucker|imagefetch|^InfoNaviRobot|^InfoTekies|^Intelliseek|^InterGET|^Iria|^Jakarta|^JennyBot|^JetCar|JikeSpider|^JOC|^JustView|^Jyxobot|^Kenjin.Spider|^Keyword.Density|libwww|^larbin|LeechFTP|LeechGet|^LexiBot|^lftp|^libWeb|^likse|^LinkextractorPro|^LinkScan|^LNSpiderguy|^LinkWalker|msnbot|MSIECrawler|MJ12bot|MegaIndex|^Magnet|^Mag-Net|^MarkWatch|Mass.Downloader|masscan|^Mata.Hari|^Memo|^MIIxpc|^NAMEPROTECT|^Navroad|^NearSite|^NetAnts|^Netcraft|^NetMechanic|^NetSpider|^NetZIP|^NextGenSearchBot|^NICErsPRO|^niki-bot|^NimbleCrawler|^Nimbostratus-Bot|^Ninja|^Nmap|nmap|^NPbot|Offline.Explorer|Offline.Navigator|OpenLinkProfiler|^Octopus|^Openfind|^OutfoxBot|Pixray|probethenet|proximic|^PageGrabber|^pavuk|^pcBrowser|^Pockey|^ProPowerBot|^ProWebWalker|^psbot|^Pump|python-requests|^QueryN.Metasearch|^RealDownload|Reaper|^Reaper|^Ripper|Ripper|Recorder|^ReGet|^RepoMonkey|^RMA|scanbot|SEOkicks-Robot|seoscanners|^Stripper|^Sucker|Siphon|Siteimprove|^SiteSnagger|SiteSucker|^SlySearch|^SmartDownload|^Snake|^Snapbot|^Snoopy|Sosospider|^sogou|spbot|^SpaceBison|^spanner|^SpankBot|Spinn4r|^Sqworm|Sqworm|Stripper|Sucker|^SuperBot|SuperHTTP|^SuperHTTP|^Surfbot|^suzuran|^Szukacz|^tAkeOut|^Teleport|^Telesoft|^TurnitinBot|^The.Intraformant|^TheNomad|^TightTwatBot|^Titan|^True_Robot|^turingos|^TurnitinBot|^URLy.Warning|^Vacuum|^VCI|VidibleScraper|^VoidEYE|^WebAuto|^WebBandit|^WebCopier|^WebEnhancer|^WebFetch|^Web.Image.Collector|^WebLeacher|^WebmasterWorldForumBot|WebPix|^WebReaper|^WebSauger|Website.eXtractor|^Webster|WebShag|^WebStripper|WebSucker|^WebWhacker|^WebZIP|Whack|Whacker|^Widow|Widow|WinHTTrack|^WISENutbot|WWWOFFLE|^WWWOFFLE|^WWW-Collector-E|^Xaldon|^Xenu|^Zade|^Zeus|ZmEu|^Zyborg|SemrushBot|^WebFuck|^MJ12bot|^majestic12|^WallpapersHD) 1;

          ~*googlebot 1;
          ~*bingbot 1;
          ~*yandexbot 1;
          ~*baiduspider 1;
          ~*slurp 1;
          ~*ahrefs 1;
          ~*semrush 1;
          ~*mj12bot 1;
          ~*dotbot 1;
          ~*seznambot 1;
        }
      '';

      virtualHosts = {
        "_" = {
          default = true;
          rejectSSL = true;
          locations."/".return = "444";
        };

        "nextcloud.kmate.org" = {
          forceSSL = true;
          sslCertificateKey = "/var/ssl/privkey.key";
          sslCertificate = "/var/ssl/fullchain.pem";
          locations."/" = {
            proxyPass = "http://127.0.0.1:11000"; # The port from your docker-compose
            proxyWebsockets = true;
            extraConfig = ''
              limit_conn addr 20;
              limit_req zone=req_limit burst=60 nodelay;
              client_max_body_size 5G;
              proxy_buffering off;
              proxy_request_buffering off;
            '';
          };
          extraConfig = ''
            if ($bad_bot) { return 444; }

            access_log /var/log/nginx/crawlers.log bot_logs if=$bad_bot;
          '';
        };

        "hl.kmate.org" = {
          forceSSL = true;
          sslCertificateKey = "/var/ssl/privkey.key";
          sslCertificate = "/var/ssl/fullchain.pem";
          locations."/jellyfin" = {
            proxyPass = "http://127.0.0.1:8096";
            proxyWebsockets = true;
            extraConfig = ''
              limit_conn addr 20;
              limit_req zone=req_limit burst=100 nodelay;
              proxy_buffering off;
            '';
          };
          locations."/seerr" = {
            proxyPass = "http://127.0.0.1:5055";
            extraConfig = ''
              set $app 'seerr';

              # Remove /seerr path to pass to the app
              rewrite ^/seerr/?(.*)$ /$1 break;

              # Redirect location headers
              proxy_redirect ^ /$app;
              proxy_redirect /setup /$app/setup;
              proxy_redirect /login /$app/login;

              # Sub filters to replace hardcoded paths
              proxy_set_header Accept-Encoding "";
              sub_filter_once off;
              sub_filter_types text/css application/javascript text/javascript application/json application/manifest+json;
              sub_filter 'href="/"' 'href="/$app"';
              sub_filter 'href="/login"' 'href="/$app/login"';
              sub_filter 'href:"/"' 'href:"/$app"';
              sub_filter '\/_next' '\/$app\/_next';
              sub_filter '/_next' '/$app/_next';
              sub_filter '/api/v1' '/$app/api/v1';
              sub_filter '/login/plex/loading' '/$app/login/plex/loading';
              sub_filter '/images/' '/$app/images/';
              sub_filter '/imageproxy/' '/$app/imageproxy/';
              sub_filter '/avatarproxy/' '/$app/avatarproxy/';
              sub_filter '/android-' '/$app/android-';
              sub_filter '/apple-' '/$app/apple-';
              sub_filter '/favicon' '/$app/favicon';
              sub_filter '/logo_' '/$app/logo_';
              sub_filter '/site.webmanifest' '/$app/site.webmanifest';
              limit_conn addr 20;
              limit_req zone=req_limit burst=60 nodelay;
            '';
          };

          locations."/".return = "444";
          locations."/films" = {
            proxyPass = "http://127.0.0.1:7777";
            extraConfig = ''
              limit_conn addr 10;
              limit_req zone=req_limit burst=40 nodelay;
              client_max_body_size 12G;
              proxy_request_buffering off;
            '';
          };

          extraConfig = ''
            if ($bad_bot) { return 444; }

            access_log /var/log/nginx/crawlers.log bot_logs if=$bad_bot;
          '';
        };
      };
    };

    # ---- Samba File Sharing -------------------------------------------------
    samba = {
      enable = true;
      openFirewall = true;
      settings = {
        global = {
          "workgroup" = "WORKGROUP";
          "server string" = "Home Samba Share";
          "netbios name" = "HOMELAB";
          "security" = "user";
          "server min protocol" = "SMB3";
          "use sendfile" = "yes";
          "aio read size" = "1";
          "aio write size" = "1";
          "min receivefile size" = "16384";
          # note: localhost is the ipv6 localhost ::1
          "hosts allow" = "192.168.0. 192.168.1. 127.0.0.1 localhost";
          "hosts deny" = "0.0.0.0/0";
          "guest account" = "nobody";
          "map to guest" = "bad user";
        };
        "public" = {
          "path" = "/mnt/khdd";
          "browseable" = "yes";
          "read only" = "yes";
          "guest ok" = "yes";
          "write list" = "mate";
          "create mask" = "0644";
          "directory mask" = "0755";
        };
      };
    };
    samba-wsdd = {
      enable = true;
      openFirewall = true;
    };

    logind.settings.Login = {
      HandleLidSwitch = "ignore";
      HandlePowerKey = "poweroff";
    };
  };
}
