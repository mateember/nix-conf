{
  description = "My NixOS flake";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";

    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    vscode-server.url = "github:nix-community/nixos-vscode-server";
    t3code = {
      url = "github:rodeyseijkens/t3code-nix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    nix-cachyos-eac-native = {
      url = "github:Yuna404/nix-cachyos-eac-native";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
  };

  outputs = {
    nixpkgs,
    nixpkgs-unstable,
    home-manager,
    vscode-server,
    t3code,
    nix-cachyos-eac-native,
    ...
  }: let
    system = "x86_64-linux";
    lib = nixpkgs.lib;
    lib-unstable = nixpkgs-unstable.lib;

    # Temporary override: upstream nix-cachyos-eac-native pins generic x86_64 7.3.5-2
    # (removed from mirror.cachyos.org). Point at CachyOS's live, signed x86_64_v3 7.3.7-2.
    eacV3Overlay = final: prev: let
      eacKernel = import "${nix-cachyos-eac-native}/eac/kernel.nix" {
        inherit (final) lib stdenvNoCC fetchurl zstd kmod;
        sources.kernel = {
          pkgname = "linux-cachyos-eac";
          pkgver = "7.3.7";
          pkgrel = "2";
          modDirVersion = "7.3.7-2-cachyos-eac";
          url = "https://mirror.cachyos.org/repo/x86_64_v3/cachyos-v3/linux-cachyos-eac-7.3.7-2-x86_64.pkg.tar.zst";
          hash = "sha256-VV00ufMT8sEX7G6lrzlK01nERHErVS0lENNz1gStdn0=";
        };
      };
      eacScripts = final.callPackage "${nix-cachyos-eac-native}/eac/scripts.nix" {
        packages = prev.cachyosKernels;
        sources.kernel = eacKernel;
      };
    in {
      cachyosKernels =
        prev.cachyosKernels
        // {
          linux-cachyos-eac = eacKernel;
          linuxPackages-cachyos-eac = final.lib.makeExtensible (_: {
            kernel = eacKernel;
            inherit (final) stdenv;
            inherit (eacKernel) kernelAtLeast kernelOlder;
          });
          inherit (eacScripts) cachyos-eac-verify;
        };
    };
  in {
    nixosConfigurations = {
      matevono = lib-unstable.nixosSystem {
        inherit system;
        modules = [
          nix-cachyos-eac-native.nixosModules.cachyos-eac
          {
            nixpkgs.overlays = [
              nix-cachyos-eac-native.overlays.pinned
              eacV3Overlay
            ];
          }
          ./hosts/matevono
          home-manager.nixosModules.home-manager
          {
            home-manager = {
              useGlobalPkgs = true;
              useUserPackages = true;
              backupFileExtension = "nixbk";
              users.mate = import ./hosts/matevono/home.nix;
              extraSpecialArgs = {
                inherit t3code;
              };
            };
          }
        ];
      };

      homelab = lib.nixosSystem {
        inherit system;
        modules = [
          vscode-server.nixosModules.default
          ./hosts/homelab
        ];
      };
    };
  };
}
