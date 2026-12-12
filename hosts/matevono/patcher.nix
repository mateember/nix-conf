{pkgs, ...}: {
  # ---- Custom Display EDID Override (eDP-1) ---------------------------------
  hardware.firmware = [
    (
      pkgs.runCommand "customedid.bin" {compressFirmware = false;} ''
        mkdir -p $out/lib/firmware/edid
        cp "${./assets/customedid.bin}" $out/lib/firmware/edid/customedid.bin
      ''
    )
  ];

  boot = {
    kernelParams = [
      "drm.edid_firmware=eDP-1:edid/customedid.bin"
      "drm_kms_helper.edid_firmware=eDP-1:edid/customedid.bin"
      "video=eDP-1:e"
    ];
  };
}
