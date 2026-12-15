# Hardware configuration for `matenix` (Intel Core i5-12400F + AMD RX 6600).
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
    device = "/dev/disk/by-uuid/37cde875-3d6c-4492-b56d-bc8c24d99104";
    fsType = "btrfs";
    options = ["subvol=nixroot" "compress=zstd:1" "noatime" "space_cache=v2"];
  };

  fileSystems."/home" = {
    device = "/dev/disk/by-uuid/37cde875-3d6c-4492-b56d-bc8c24d99104";
    fsType = "btrfs";
    options = ["subvol=home" "compress=zstd:1" "noatime"];
  };

  fileSystems."/home/mate/Games" = {
    device = "/dev/disk/by-uuid/37cde875-3d6c-4492-b56d-bc8c24d99104";
    fsType = "btrfs";
    options = ["subvol=Games" "compress=zstd:1" "noatime" "x-gvfs-trash" "user" "exec" "defaults"];
  };

  fileSystems."/mnt/HDD" = {
    device = "/dev/disk/by-uuid/562076C82076AF1D";
    fsType = "ntfs3";
    noCheck = true;
    options = [
      "rw"
      "uid=1000"
      "gid=100"
      "umask=0022"
      "iocharset=utf8"
      "windows_names"
      "hide_dot_files"
      "prealloc"
      "noatime"
      "nofail"
      "x-systemd.device-timeout=5s"
      "x-gvfs-show"
      "x-gvfs-trash"
      "exec"
    ];
  };

  fileSystems."/boot" = {
    device = "/dev/disk/by-uuid/6C92-1F7A";
    fsType = "vfat";
    options = ["fmask=0077" "dmask=0077" "noauto" "x-systemd.automount" "x-systemd.idle-timeout=60"];
  };

  zramSwap.enable = true;
  swapDevices = [
    {
      device = "/var/lib/swapfile";
    }
  ];
  networking.useDHCP = lib.mkDefault true;

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  hardware.cpu.intel.updateMicrocode = true;
  hardware.enableAllFirmware = true;
}
