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
    helium = {
      url = "github:amaanq/helium-flake";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    nix-cachyos-kernel = {
      url = "github:xddxdd/nix-cachyos-kernel";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    nyaralo-heating = {
      url = "path:/home/mate/Projects/nyaralo-okosotthon";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = {
    nixpkgs,
    nixpkgs-unstable,
    home-manager,
    vscode-server,
    t3code,
    helium,
    nix-cachyos-kernel,
    nyaralo-heating,
    ...
  }: let
    system = "x86_64-linux";
    lib = nixpkgs.lib;
    lib-unstable = nixpkgs-unstable.lib;
  in {
    nixosConfigurations = {
      matevono = lib-unstable.nixosSystem {
        inherit system;
        modules = [
          nix-cachyos-kernel.nixosModules.epic-eac
          {
            nixpkgs.overlays = [nix-cachyos-kernel.overlays.pinned];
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
                inherit t3code helium;
              };
            };
          }
        ];
      };

      matenix = lib-unstable.nixosSystem {
        inherit system;
        modules = [
          nix-cachyos-kernel.nixosModules.epic-eac
          {
            nixpkgs.overlays = [nix-cachyos-kernel.overlays.pinned];
          }
          ./hosts/matenix
          home-manager.nixosModules.home-manager
          {
            home-manager = {
              useGlobalPkgs = true;
              useUserPackages = true;
              backupFileExtension = "nixbk";
              users.mate = import ./hosts/matenix/home.nix;
              extraSpecialArgs = {
                inherit t3code helium;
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

      nyaralo-pi = lib.nixosSystem {
        system = "aarch64-linux";
        modules = [
          nyaralo-heating.nixosModules.nyaralo-heating
          ./hosts/nyaralo-pi
        ];
      };

      nyaralo-pi-sd = lib.nixosSystem {
        system = "aarch64-linux";
        modules = [
          "${nixpkgs}/nixos/modules/installer/sd-card/sd-image-aarch64.nix"
          nyaralo-heating.nixosModules.nyaralo-heating
          ./hosts/nyaralo-pi
          {
            sdImage.compressImage = true;
          }
        ];
      };
    };
  };
}
