# Placeholder hardware configuration for `matenix` (Intel Core i5-12400F + AMD RX 6600).
#
# Before deploying on the physical machine, regenerate disk UUIDs and mount points with:
#   nixos-generate-config --show-hardware-config
# and replace the `fileSystems` / `swapDevices` / `initrd.availableKernelModules` entries below.
{
  lib,
  modulesPath,
  ...
}: {
  imports = [
    (modulesPath + "/installer/scan/not-detected.nix")
  ];

  boot.initrd.availableKernelModules = ["xhci_pci" "ahci" "nvme" "usbhid" "usb_storage" "sd_mod"];
  boot.initrd.kernelModules = [];
  boot.kernelModules = ["kvm-intel"];
  boot.extraModulePackages = [];

  fileSystems."/" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "btrfs";
    options = ["subvol=nixroot" "compress=zstd:1" "noatime"];
  };

  fileSystems."/boot" = {
    device = "/dev/disk/by-label/boot";
    fsType = "vfat";
    options = ["fmask=0077" "dmask=0077" "noauto" "x-systemd.automount" "x-systemd.idle-timeout=60"];
  };

  swapDevices = [];
  zramSwap.enable = true;

  networking.useDHCP = lib.mkDefault true;

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  hardware.cpu.intel.updateMicrocode = true;
  hardware.enableAllFirmware = true;
}
