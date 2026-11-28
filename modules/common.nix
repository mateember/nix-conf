{
  lib,
  pkgs,
  ...
}: {
  # Flake and Nix settings
  nix = {
    settings = {
      experimental-features = ["nix-command" "flakes"];
      cores = 0;
      max-jobs = "auto";
      allowed-users = ["mate"];
    };
    optimise = {
      automatic = true;
      dates = ["weekly"];
    };
    gc = {
      automatic = true;
      dates = "weekly";
      options = lib.mkDefault "--delete-older-than 7d";
    };
  };

  nixpkgs.config.allowUnfree = true;

  # Shared kernel & TCP BBR network tuning
  boot = {
    consoleLogLevel = 3;
    kernelModules = ["tcp_bbr"];
    kernel.sysctl = {
      "net.ipv4.tcp_congestion_control" = "bbr";
      "net.core.default_qdisc" = "fq";
      "net.core.wmem_max" = 33554432;
      "net.core.rmem_max" = 33554432;
      "net.ipv4.tcp_rmem" = "4096 87380 33554432";
      "net.ipv4.tcp_wmem" = "4096 87380 33554432";
    };
    loader.efi.canTouchEfiVariables = true;
  };

  # Time zone & locale settings
  time.timeZone = "Europe/Budapest";
  i18n.defaultLocale = "en_US.UTF-8";
  services.xserver.xkb.layout = "hu";

  # Base user group & account
  users = {
    groups.mate = {
      name = "mate";
      gid = 1000;
    };
    users.mate = {
      isNormalUser = true;
    };
  };

  # Tailscale mesh VPN
  services.tailscale = {
    enable = true;
    openFirewall = true;
  };

  programs.fish.enable = true;

  # nix-ld for running unpatched dynamic binaries (core CLI libs; desktop/GPU libs live in hosts/matevono)
  programs.nix-ld = {
    enable = true;
    libraries = with pkgs; [
      bzip2
      curl
      curlWithGnuTls
      dbus
      e2fsprogs
      expat
      fuse
      fuse3
      glib
      gmp
      icu
      keyutils.lib
      libcap
      libgcrypt
      libgpg-error
      libidn
      libusb1
      libuuid
      libxcrypt-legacy
      libxml2
      nspr
      nss
      openssl
      p11-kit
      python3
      stdenv.cc.cc
      stdenv.cc.cc.lib
      tbb
      udev
      xz
      zlib
    ];
  };

  # Common CLI packages present on all hosts
  environment.systemPackages = with pkgs; [
    alejandra
    vim
    wget
    git
    lazygit
    starship
    zoxide
    btop
    killall
    rclone
    unzip
    lshw
    dmidecode
    gcc
    (pkgs.writeShellScriptBin "python" ''
      export LD_LIBRARY_PATH=$NIX_LD_LIBRARY_PATH
      exec ${pkgs.python3}/bin/python "$@"
    '')
  ];
}
