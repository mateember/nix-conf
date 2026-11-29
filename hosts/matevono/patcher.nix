{
  config,
  pkgs,
  ...
}: let
  kernelPackages = config.boot.kernelPackages;
  kernel = kernelPackages.kernel;

  # Out-of-tree rebuild of ONLY the i915 module (keeps the binary-cached NixOS
  # kernel while applying our 1-line Meteor Lake GT0 Render PG workaround).
  # Installed into `updates/` so depmod and initrd prefer it over the stock
  # `kernel/drivers/gpu/drm/i915/i915.ko.xz`.
  i915MtlPatched = kernel.stdenv.mkDerivation {
    pname = "i915-mtl-no-render-pg";
    version = kernel.version;

    src = kernel.src;

    nativeBuildInputs = kernel.moduleBuildDependencies;

    # Unpack only drivers/gpu/drm/i915 (and the single header it includes from
    # drivers/platform/x86/) from the kernel tarball to keep build fast.
    unpackPhase = ''
      runHook preUnpack
      tar -xf "$src" --strip-components=1 --wildcards \
        "linux-*/drivers/gpu/drm/i915" \
        "linux-*/drivers/platform/x86/intel_ips.h"
      runHook postUnpack
    '';

    patches = [
      ./patches/i915-mtl-disable-render-pg.patch
      ./patches/i915-mtl-disable-guc-rc.patch
    ];

    dontConfigure = true;
    enableParallelBuilding = true;

    makeFlags =
      kernelPackages.kernelModuleMakeFlags
      ++ [
        "-C"
        "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
        "INSTALL_MOD_DIR=updates"
      ];

    # i915 trace headers set TRACE_INCLUDE_PATH=../../drivers/gpu/drm/i915
    # relative to include/trace/; expose that relative path for out-of-tree M=.
    preBuild = ''
      mkdir -p "$PWD/include/trace"
      makeFlagsArray+=(
        "M=$PWD/drivers/gpu/drm/i915"
        "KCFLAGS=-I$PWD/include/trace"
        "INSTALL_MOD_PATH=$out"
      )
    '';

    buildFlags = ["modules"];
    installTargets = ["modules_install"];

    # Fail loudly on a kernel bump if kbuild ever stops installing updates/i915.ko*
    # (instead of quietly falling back to the stock in-tree i915 module).
    postInstall = ''
      shopt -s nullglob
      mods=("$out/lib/modules/${kernel.modDirVersion}/updates/i915.ko"*)
      if [ "''${#mods[@]}" -eq 0 ]; then
        echo "ERROR: patched i915 module missing from $out/lib/modules/${kernel.modDirVersion}/updates/" >&2
        exit 1
      fi
    '';

    meta = {
      description = "Patched i915 kernel module disabling Meteor Lake GT0 Render Power-Gating (drm/xe#7953)";
      platforms = ["x86_64-linux"];
    };
  };
in {
  assertions = [
    {
      assertion = builtins.elem "i915" config.boot.initrd.kernelModules;
      message = "patcher.nix expects i915 in boot.initrd.kernelModules so the patched MTL Render PG override is active from early boot.";
    }
    {
      assertion = !(builtins.any (p: p == "i915.force_probe=!*") config.boot.kernelParams);
      message = "patcher.nix i915 override is incompatible with i915.force_probe=!* in boot.kernelParams.";
    }
  ];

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

    # ---- Patched i915 Module (MTL GT0 Render PG Workaround) -----------------
    extraModulePackages = [
      i915MtlPatched
    ];
  };
}
