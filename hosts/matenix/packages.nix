{
  lib,
  pkgs,
  ...
}: {
  nixpkgs.config.allowInsecurePredicate = pkg:
    builtins.elem (lib.getName pkg) [
      "ventoy"
    ];

  programs = {
    fish.package = pkgs.fish;
    zsh.enable = true;
    fuse.userAllowOther = true;

    # Desktop/GUI/3D/audio runtime libs for unpatched binaries (merged with modules/common.nix)
    nix-ld.libraries = with pkgs; [
      SDL
      SDL2
      SDL2_image
      SDL2_mixer
      SDL2_ttf
      SDL_image
      SDL_mixer
      alsa-lib
      at-spi2-atk
      at-spi2-core
      atk
      cairo
      cups
      dbus-glib
      desktop-file-utils
      egl-wayland
      flac
      fontconfig
      freeglut
      freetype
      fribidi
      gdk-pixbuf
      glew_1_10
      gst_all_1.gst-plugins-base
      gst_all_1.gst-plugins-ugly
      gst_all_1.gstreamer
      harfbuzz
      libGL
      libGLU
      libcaca
      libcanberra
      libclang.lib
      libdbusmenu
      libdrm
      libglvnd
      libice
      libjack2
      libjpeg
      libmikmod
      libogg
      libpciaccess
      libpng
      libpulseaudio
      librsvg
      libsamplerate
      libsm
      libthai
      libtheora
      libtiff
      libudev0-shim
      libvdpau
      libvorbis
      libvpx
      libx11
      libxcb
      libxcb-image
      libxcb-keysyms
      libxcb-render-util
      libxcb-util
      libxcb-wm
      libxcomposite
      libxcursor
      libxdamage
      libxext
      libxfixes
      libxft
      libxi
      libxinerama
      libxkbcommon
      libxmu
      libxrandr
      libxrender
      libxscrnsaver
      libxt
      libxtst
      libxxf86vm
      mesa
      pango
      pixman
      speex
      vulkan-loader
      wayland
      xkeyboard-config
    ];

    appimage = {
      enable = true;
      binfmt = true;
      package = pkgs.appimage-run.override {
        # buildFHSEnv = args: pkgs.buildFHSEnv (args // {multiArch = true;});
        extraPkgs = p:
          with p; [
            webkitgtk_4_1
            gtk3
            libsoup_3
            libayatana-appindicator
            glib-networking
            gsettings-desktop-schemas
            pulseaudio
          ];
      };
    };

    steam = {
      enable = true;
      remotePlay.openFirewall = true;
      localNetworkGameTransfers.openFirewall = true;
      gamescopeSession.enable = true;
    };

    gamescope = {
      enable = true;
      capSysNice = true;
    };

    nm-applet.enable = false;
    xfconf.enable = true;
    dconf.enable = true;

    nautilus-open-any-terminal = {
      enable = true;
      terminal = "kitty";
    };

    thunar = {
      enable = false;
      plugins = with pkgs; [
        thunar-archive-plugin
        thunar-vcs-plugin
        thunar-media-tags-plugin
      ];
    };
  };

  documentation.dev.enable = true;

  environment.systemPackages = with pkgs; [
    # --- Core CLI & System Utilities ---
    nano
    curl
    which
    file
    tree
    ripgrep
    fd
    fzf
    lsof
    rar
    e2fsprogs
    ntfs3g
    ventoy

    # --- Hardware Diagnostics, GPU Monitoring & Low-level ---
    pciutils
    usbutils
    lm_sensors
    amdgpu_top
    vulkan-tools
    ddcutil
    edid-decode
    efibootmgr
    v4l-utils
    libva-utils

    # --- Networking, Security & Polkit ---
    ethtool
    socat
    netcat-openbsd
    dig
    strongswan
    networkmanager-strongswan
    polkit_gnome
    libsecret

    # --- Audio, Video & Codecs ---
    alsa-utils
    pavucontrol
    pamixer
    playerctl
    vlc
    jellyfin-ffmpeg
    sox

    # --- Desktop & GUI Integration (KDE / GNOME / Hyprland) ---
    nautilus
    nautilus-python
    file-roller
    snapshot
    gnome-disk-utility
    baobab
    gnome-control-center
    evince
    snixembed
    libnotify
    libsixel
    kdePackages.plasma-integration
    kdePackages.qtstyleplugin-kvantum
    kdePackages.kdecoration
    kdePackages.kwallet
    kdePackages.kwalletmanager
    kdePackages.kwallet-pam
    kdePackages.extra-cmake-modules
    sddm-sugar-dark
    fuse
    sshfs-fuse
    icu
    taler-sync

    # --- Development Tools, Compilers & Libraries ---
    nix-prefetch-git
    gnumake
    cmake
    clang
    llvm
    lld
    gdb
    valgrind
    flex
    bison
    elfutils
    tinycc
    libxml2
    uv
    gfortran
    # Use top-level `octavePackages` (cached on cache.nixos.org) instead of
    # `octaveFull.pkgs`, which Hydra does not build and forces compiling all
    # packages from source.
    (octaveFull.withPackages (_: with octavePackages; [symbolic control io signal]))
    texliveFull
    xterm
    man-pages
    man-pages-posix

    # --- SDR & Radio ---
    rtl-sdr

    # --- Terminals & CLI Utilities ---
    kitty
    ghostty
    kdePackages.konsole
    bat
    tldr
    bc
    geekbench

    # --- Wayland, Desktop & Qt Theming ---
    wl-clipboard-rs
    xwayland-satellite
    qt6Packages.qt6ct
    kdePackages.kirigami
    kdePackages.okular

    # --- Applications, Browsers, Gaming & Remote Access ---
    firefox
    github-desktop
    freerdp
    mangohud

    # --- Mobile Device Tools (Apple & Android) ---
    android-tools
    libimobiledevice
    idevicerestore
    ifuse
  ];
}
