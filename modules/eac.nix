# Easy Anti-Cheat (Linux v2) specialisation backed by official upstream
# `xddxdd/nix-cachyos-kernel` (prebuilt, CachyOS-signed kernel & systemd-boot).
#
# Normal NixOS boots through Limine with the host's default kernel/modules; the `eac`
# specialisation is published to `/boot/EFI/cachyos-eac/` via Limine's rebuild
# hook and launched directly from UEFI firmware (`CachyOS EAC` entry) so TPM 2.0
# measured boot and CachyOS distributor signatures remain intact.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.cachyosEac;
  eac = pkgs.cachyosKernels;
  eacKernelPackages = eac.linuxPackages-cachyos-eac;
  eacKernel = eacKernelPackages.kernel;
  caDer = "${eac.cachyos-eac-signing-key}/cachyos-eac-ca.der";
  caPem = pkgs.runCommand "cachyos-eac-ca.crt" {nativeBuildInputs = [pkgs.openssl];} ''
    openssl x509 -inform DER -in ${lib.escapeShellArg caDer} -out "$out"
  '';
  loader = "${eac.systemd-boot-cachyos-signed}/systemd-bootx64.efi";

  eacKernelParams = [
    "lockdown=integrity"
    "lsm=landlock,lockdown,yama,integrity,bpf"
    "iommu.passthrough=0"
    "intel_iommu=on"
    "amd_iommu=on"
    "module.sig_enforce=1"
    "sysctl.kernel.kexec_load_disabled=1"
  ];

  deployScript = pkgs.writeText "cachyos-eac-deploy.py" ''
    """Publish a signed EAC BootSpec alongside, not through, Limine."""

    import argparse
    import fcntl
    import hashlib
    import json
    import os
    import re
    import shutil
    import struct
    import subprocess
    import tempfile
    import uuid
    from pathlib import Path

    BOOTSPEC = "org.nixos.bootspec.v1"
    PREFIX = "/EFI/cachyos-eac/"
    CURRENT = "cachyos-eac.conf"
    PREVIOUS = "cachyos-eac-previous.conf"
    SECURE_BOOT = Path(
        "/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c"
    )
    DB = Path("/sys/firmware/efi/efivars/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f")
    STORE = re.compile(r"/nix/store/[0-9a-z]{32}-[^/\s]+")
    ASSET = re.compile(r"eac-(?:kernel|initrd)-[0-9a-f]{64}")
    X509 = uuid.UUID("a5c059a1-94e4-4aa7-87b5-ab155c2bf072").bytes_le
    REQUIRED = {
        "lockdown=integrity",
        "iommu.passthrough=0",
        "module.sig_enforce=1",
        "sysctl.kernel.kexec_load_disabled=1",
    }


    def require(condition, message):
        if not condition:
            raise ValueError(message)


    def enrolled(data, certificate):
        remaining = data[4:]
        while remaining:
            require(len(remaining) >= 28, "Malformed UEFI signature database")
            kind, size, header, entry = struct.unpack_from("<16sIII", remaining)
            start = 28 + header
            require(
                start <= size <= len(remaining) and entry >= 16 and (size - start) % entry == 0,
                "Malformed UEFI signature list",
            )
            if kind == X509:
                for offset in range(start, size, entry):
                    if remaining[offset + 16 : offset + entry] == certificate:
                        return True
            remaining = remaining[size:]
        return False


    def read_spec(spec):
        spec = spec.resolve(strict=True)
        require(STORE.fullmatch(str(spec)), f"Invalid specialisation: {spec}")
        document = json.loads((spec / "boot.json").read_text())
        boot = document[BOOTSPEC]
        require(
            not boot.get("initrdSecrets")
            and not document.get("org.nixos.extra-initrd.v1", {}).get("paths"),
            "Additional initrds or boot-time initrd secrets are not supported",
        )
        init = spec / "init"
        require(boot["init"] == str(init) and os.access(init, os.X_OK), "Invalid BootSpec init")
        for name in ("kernel", "initrd"):
            path = Path(boot[name])
            require(
                path.is_file() and path.resolve() == (spec / name).resolve(),
                f"BootSpec {name} does not match the specialisation",
            )
        params = boot["kernelParams"]
        require(
            all(isinstance(p, str) and not re.search(r"[\n\r\0]|^init=", p) for p in params)
            and REQUIRED.issubset(params),
            "Invalid EAC kernel parameters",
        )
        for setting in (p.split("=", 1)[0] + "=" for p in REQUIRED):
            require(
                [p for p in params if p.startswith(setting)][-1] in REQUIRED,
                f"Conflicting kernel parameter: {setting}",
            )
        lsm = [p for p in params if p.startswith("lsm=")]
        require(lsm and "bpf" in lsm[-1][4:].split(","), "BPF LSM missing from BootSpec")
        return spec, boot


    def pretty_entry(boot, kernel, initrd, title="NixOS (CachyOS EAC)"):
        return (
            f"title {title}\n"
            f"linux {PREFIX}{kernel}\n"
            f"initrd {PREFIX}{initrd}\n"
            f"options init={boot['init']} {' '.join(boot['kernelParams'])}\n"
        )


    def digest(path):
        with path.open("rb") as stream:
            return hashlib.file_digest(stream, "sha256").hexdigest()


    def sync_dir(path):
        fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)


    def atomic_file(target, write):
        with tempfile.NamedTemporaryFile(dir=target.parent, prefix=".eac-", delete=False) as f:
            temp = Path(f.name)
        try:
            with temp.open("wb") as stream:
                write(stream)
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(temp, target)
            sync_dir(target.parent)
        finally:
            temp.unlink(missing_ok=True)


    def copy_checked(source, target):
        expected = digest(source)
        if target.is_file() and digest(target) == expected:
            return

        def write(out):
            with source.open("rb") as stream:
                shutil.copyfileobj(stream, out)
            out.flush()
            require(digest(Path(out.name)) == expected, f"Copy verification failed: {target}")

        atomic_file(target, write)


    def root_link(roots, name, target):
        temp = roots / f".{name}"
        temp.unlink(missing_ok=True)
        temp.symlink_to(target)
        os.replace(temp, roots / name)
        sync_dir(roots)


    def installed_entry(path, dest, check):
        if not path.exists():
            return None
        text = path.read_text()
        options = re.findall(r"^options\s+init=(\S+)/init(?:\s|$)", text, re.M)
        paths = re.findall(r"^(linux|initrd)\s+(\S+)$", text, re.M)
        require(
            len(options) == 1
            and STORE.fullmatch(options[0])
            and Path(options[0], "init").is_file()
            and sorted(k for k, _ in paths) == ["initrd", "linux"],
            "Existing EAC entry cannot be retained safely",
        )
        for kind, asset in paths:
            require(asset.startswith(PREFIX), f"Unexpected EAC asset: {asset}")
            file = Path(asset).name
            require(asset == PREFIX + file and (dest / file).is_file(), f"Missing EAC asset: {asset}")
            if kind == "linux":
                check(dest / file)
        return Path(options[0]), text


    def prune(dest, entries, limine):
        configs = list(entries.glob("*.conf"))
        if limine.is_file():
            configs.append(limine)
        references = "\n".join(p.read_text() for p in configs).lower()
        for path in dest.iterdir():
            if ASSET.fullmatch(path.name) and not path.is_symlink() and path.is_file():
                if PREFIX.lower() + path.name not in references:
                    path.unlink()


    def publish(spec, esp, roots, loader, check, default_entry, timeout, limine_title):
        spec, boot = read_spec(spec)
        kernel, initrd = (Path(boot[f]) for f in ("kernel", "initrd"))
        check(kernel)
        check(loader)
        dest = esp / PREFIX.lstrip("/")
        entries = esp / "loader/entries"
        dest.mkdir(parents=True, exist_ok=True)
        entries.mkdir(parents=True, exist_ok=True)
        current, previous = (entries / name for name in (CURRENT, PREVIOUS))
        old = installed_entry(current, dest, check)
        prev = installed_entry(previous, dest, check)
        if old:
            root_link(roots, "current", old[0])
        if prev:
            root_link(roots, "previous", prev[0])
        root_link(roots, "pending", spec)

        kernel_name = "eac-kernel-" + digest(kernel)
        initrd_name = "eac-initrd-" + digest(initrd)
        loader_target = dest / "systemd-bootx64.efi"
        files = [(kernel, dest / kernel_name), (initrd, dest / initrd_name), (loader, loader_target)]
        prune(dest, entries, esp / "limine/limine.conf")
        size = sum(
            src.stat().st_size for src, dst in files
            if not dst.is_file() or digest(src) != digest(dst)
        )
        require(shutil.disk_usage(esp).free >= size + 8 * 1024**2, "ESP full; EAC entry left intact")
        for source, target in files:
            copy_checked(source, target)

        if old and old[0] != spec:
            rescue = re.sub(r"^title .*", "title NixOS (CachyOS EAC, previous)", old[1], count=1, flags=re.M)
            atomic_file(previous, lambda f: f.write(rescue.encode()))
            root_link(roots, "previous", old[0])
        atomic_file(current, lambda f: f.write(pretty_entry(boot, kernel_name, initrd_name).encode()))
        atomic_file(
            entries / "limine.conf",
            lambda f: f.write(f"title {limine_title}\nefi /EFI/limine/BOOTX64.EFI\n".encode()),
        )
        atomic_file(
            esp / "loader/loader.conf",
            lambda f: f.write(
                f"default {default_entry}\ntimeout {timeout}\nconsole-mode max\neditor no\n".encode()
            ),
        )
        root_link(roots, "current", spec)
        (roots / "pending").unlink(missing_ok=True)
        sync_dir(roots)
        prune(dest, entries, esp / "limine/limine.conf")
        print(f"CachyOS EAC updated: {spec}")


    def main():
        parser = argparse.ArgumentParser(description=__doc__)
        parser.add_argument("--esp", type=Path, required=True)
        parser.add_argument("--loader", type=Path, required=True)
        parser.add_argument("--ca", type=Path, required=True)
        parser.add_argument("--ca-der", type=Path, required=True)
        parser.add_argument("--default-entry", default="limine.conf")
        parser.add_argument("--timeout", type=int, default=3)
        parser.add_argument("--limine-title", default="Limine")
        parser.add_argument("specialisation", type=Path)
        args = parser.parse_args()
        require(os.geteuid() == 0, "ESP deployment requires root")
        require(SECURE_BOOT.read_bytes()[4:5] == b"\1", "Secure Boot must remain enabled")
        certificate = args.ca_der.read_bytes()
        require(
            subprocess.check_output(["openssl", "x509", "-in", str(args.ca), "-outform", "DER"])
            == certificate,
            "CachyOS CA PEM and DER differ",
        )
        require(enrolled(DB.read_bytes(), certificate), "CachyOS CA is not enrolled in UEFI db")
        # Trigger x-systemd.automount (if configured) before querying findmnt,
        # which may report both "autofs" and "vfat" lines for automounted ESPs.
        os.listdir(args.esp)
        fstype = subprocess.check_output(
            ["findmnt", "-rn", "-o", "FSTYPE", "--mountpoint", str(args.esp)], text=True
        )
        require("vfat" in fstype.splitlines(), "An ESP must be mounted at the configured path")
        roots = Path("/nix/var/nix/gcroots/cachyos-eac")
        roots.mkdir(parents=True, exist_ok=True)
        with Path("/run/cachyos-eac.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)

            def verify(path):
                subprocess.run(["sbverify", "--cert", str(args.ca), str(path)], check=True)

            publish(
                args.specialisation,
                args.esp,
                roots,
                args.loader,
                verify,
                args.default_entry,
                args.timeout,
                args.limine_title,
            )


    if __name__ == "__main__":
        try:
            main()
        except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as err:
            raise SystemExit(f"CachyOS EAC: {err}") from err
  '';

  cachyos-eac-deploy = pkgs.writeShellApplication {
    name = "cachyos-eac-deploy";
    runtimeInputs = with pkgs; [python3 openssl sbsigntool util-linux];
    text = ''
      exec python3 ${deployScript} \
        --esp ${lib.escapeShellArg config.boot.loader.efi.efiSysMountPoint} \
        --loader ${lib.escapeShellArg loader} \
        --ca ${lib.escapeShellArg "${caPem}"} \
        --ca-der ${lib.escapeShellArg caDer} \
        --default-entry ${lib.escapeShellArg cfg.defaultEntry} \
        --timeout ${lib.escapeShellArg (toString cfg.timeout)} \
        --limine-title ${lib.escapeShellArg cfg.limineTitle} "$@"
    '';
  };

  cachyos-eac-boot-once = pkgs.writeShellApplication {
    name = "cachyos-eac-boot-once";
    runtimeInputs = with pkgs; [efibootmgr systemd coreutils gnused gnugrep];
    text = ''
      dry_run=0
      reboot=1
      while [ "$#" -gt 0 ]; do
        case "$1" in
          --dry-run) dry_run=1; shift ;;
          --no-reboot) reboot=0; shift ;;
          -h|--help)
            echo "Usage: cachyos-eac-boot-once [--dry-run] [--no-reboot]"
            exit 0
            ;;
          *) echo "unknown option: $1" >&2; exit 1 ;;
        esac
      done
      [ "$(id -u)" -eq 0 ] || { echo "error: must be run as root" >&2; exit 1; }
      num=$(efibootmgr | sed -n 's/^Boot\([0-9A-F]\{4\}\)\* CachyOS EAC.*/\1/p' | head -n1)
      [ -n "$num" ] || { echo 'error: no "CachyOS EAC" UEFI entry found' >&2; exit 1; }
      printf 'CachyOS EAC firmware entry: %s\n' "$num"
      if [ "$dry_run" -eq 1 ]; then
        printf '+ efibootmgr --bootnext %s\n' "$num"
        exit 0
      fi
      efibootmgr --bootnext "$num"
      if [ "$reboot" -eq 1 ]; then
        printf 'Rebooting into CachyOS EAC in 5 seconds (Ctrl-C to cancel)...\n'
        sleep 5
        systemctl reboot
      fi
    '';
  };

  cachyos-eac-verify = pkgs.writeShellApplication {
    name = "cachyos-eac-verify";
    runtimeInputs = with pkgs; [sbsigntool systemd coreutils gnugrep kmod sbctl mokutil];
    text = ''
      ok=0; bad=0
      pass() { printf '[ OK ] %s\n' "$*"; ok=$((ok + 1)); }
      fail() { printf '[FAIL] %s\n' "$*"; bad=$((bad + 1)); }

      if mokutil --sb-state 2>/dev/null | grep -q 'SecureBoot enabled'; then
        pass "Secure Boot is enabled"
      else
        fail "Secure Boot is not enabled"
      fi

      if [ -e /sys/class/tpm/tpm0 ]; then
        pass "TPM 2.0 present"
      else
        fail "no TPM device at /sys/class/tpm/tpm0"
      fi

      if grep -q '\[integrity\]' /sys/kernel/security/lockdown 2>/dev/null; then
        pass "lockdown is in [integrity] mode"
      else
        fail "lockdown is not [integrity]"
      fi

      if grep -qw bpf /sys/kernel/security/lsm 2>/dev/null; then
        pass "BPF LSM is active"
      else
        fail "BPF LSM is not active"
      fi

      if [ "$(cat /sys/module/module/parameters/sig_enforce 2>/dev/null)" = "Y" ]; then
        pass "module signature enforcement is on"
      else
        fail "module signature enforcement is off"
      fi

      if [ "$(cat /proc/sys/kernel/kexec_load_disabled 2>/dev/null)" = "1" ]; then
        pass "kexec is disabled"
      else
        fail "kexec is not disabled"
      fi

      for opt in lockdown=integrity module.sig_enforce=1 iommu.passthrough=0; do
        if grep -q -- "$opt" /proc/cmdline; then
          pass "cmdline has $opt"
        else
          fail "cmdline missing $opt"
        fi
      done

      if [ "$(uname -r)" = ${lib.escapeShellArg eacKernel.modDirVersion} ]; then
        pass "running EAC kernel ${eacKernel.modDirVersion}"
      else
        fail "running $(uname -r), expected ${eacKernel.modDirVersion}"
      fi

      krnl=/run/booted-system/kernel
      [ -e "$krnl" ] || krnl=/run/current-system/kernel
      if sbverify --cert ${lib.escapeShellArg "${caPem}"} "$krnl" >/dev/null 2>&1; then
        pass "EAC kernel is signed by CachyOS EAC CA"
      else
        fail "EAC kernel signature verification failed ($krnl)"
      fi

      esp=$(bootctl --print-esp-path 2>/dev/null || true)
      esp=''${esp%/}
      if [ -n "$esp" ] && sbverify --cert ${lib.escapeShellArg "${caPem}"} "$esp/EFI/cachyos-eac/systemd-bootx64.efi" >/dev/null 2>&1; then
        pass "systemd-boot is signed by CachyOS EAC CA"
      else
        fail "systemd-boot signature verification failed"
      fi

      if sbctl list-enrolled-keys 2>/dev/null | grep -q 'CachyOS EAC CA'; then
        pass "CachyOS EAC CA is enrolled in Secure Boot db"
      else
        fail "CachyOS EAC CA not found in Secure Boot db"
      fi

      if sbctl list-files 2>/dev/null | grep -q 'cachyos-eac'; then
        fail "sbctl tracks cachyos-eac files; remove them with sbctl remove-file"
      else
        pass "sbctl does not track cachyos-eac files"
      fi

      groups=$(find /sys/kernel/iommu_groups -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
      if [ "$groups" -gt 0 ]; then
        pass "IOMMU active ($groups groups)"
      else
        fail "no IOMMU groups found"
      fi

      printf '\n'
      if [ "$bad" -eq 0 ]; then
        printf 'All %d checks passed.\n' "$ok"
        exit 0
      fi
      printf '%d of %d checks failed.\n' "$bad" "$((ok + bad))"
      exit 1
    '';
  };

  xpad-gip-wake = pkgs.stdenv.mkDerivation {
    pname = "xpad-gip-wake";
    version = "0.1.0";
    dontUnpack = true;
    buildPhase = ''
      runHook preBuild
      "$CC" -O2 -Wall -Wextra -Werror -std=c11 ${./xpad-gip-wake.c} -o xpad-gip-wake
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm755 xpad-gip-wake "$out/bin/xpad-gip-wake"
      runHook postInstall
    '';
    meta.mainProgram = "xpad-gip-wake";
  };
in {
  options.cachyosEac = {
    defaultEntry = lib.mkOption {
      type = lib.types.enum ["cachyos-eac.conf" "limine.conf"];
      default = "limine.conf";
      description = "Default systemd-boot entry written to /boot/loader/loader.conf.";
    };
    timeout = lib.mkOption {
      type = lib.types.int;
      default = 3;
      description = "systemd-boot menu timeout in seconds.";
    };
    limineTitle = lib.mkOption {
      type = lib.types.str;
      default = "Limine";
      description = "Title of the systemd-boot entry that chainloads Limine.";
    };
    xpadGipWake.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Run xpad-gip-wake in the EAC specialisation to auto-rebind xpad when an already-plugged Xbox One/Series controller wakes up.";
    };
  };

  config = {
    # Prevent live-switching between the normal kernel and the EAC kernel.
    system.switch.inhibitors.cachyos-eac = "normal";

    # Deploy the signed EAC BootSpec alongside Limine on every rebuild/rollback.
    boot.loader.limine.extraInstallCommands = lib.mkAfter ''
      if [ -e "$1/specialisation/eac" ]; then
        ${lib.getExe cachyos-eac-deploy} "$1/specialisation/eac"
      fi
    '';

    specialisation.eac.configuration = {
      system.switch.inhibitors.cachyos-eac = lib.mkForce "eac-${eacKernel.modDirVersion}";

      # When rebuilding directly with `--specialisation eac`, `$1` is the EAC
      # specialisation rather than the outer (normal/Zen) system. Resolve the
      # parent generation from the system profile and delegate to the outer
      # Limine installer so Limine's top default `/NixOS` entry stays on the
      # normal kernel while `cachyos-eac-deploy` still updates `systemd-boot`.
      system.build.installBootLoader = lib.mkForce (
        pkgs.writeScript "limine-eac-install.sh" ''
          #!${pkgs.runtimeShell}
          set -euo pipefail
          target=$(${pkgs.coreutils}/bin/readlink -f "$1")
          outer=""
          for profile in /nix/var/nix/profiles/system /nix/var/nix/profiles/system-profiles/* /nix/var/nix/profiles/system-*-link; do
            if [ -e "$profile/specialisation/eac" ] && [ "$(${pkgs.coreutils}/bin/readlink -f "$profile/specialisation/eac")" = "$target" ]; then
              outer=$(${pkgs.coreutils}/bin/readlink -f "$profile")
              break
            fi
          done
          if [ -n "$outer" ]; then
            exec ${config.system.build.installBootLoader} "$outer"
          fi
          ${config.system.build.installBootLoader} "$target"
          ${lib.getExe cachyos-eac-deploy} "$target"
        ''
      );

      # Official upstream module for Epic's unmodified Easy Anti-Cheat installer & service
      # (checks nix-ld/polkit/pkexec and creates /usr/local/bin & sockets.target.d).
      services.epic-eac.enable = true;

      # CachyOS EAC only ships in-tree signed modules (`xpad`, `hid-microsoft`), not out-of-tree
      # `xone`/`xpadneo`. Disabling `xone`/`xpadneo` restores in-tree `xpad` without wiping
      # unrelated module blacklists (like `ip_tables` and `usblp`) and avoids failed `hid_xpadneo` loads.
      hardware.xone.enable = lib.mkForce false;
      hardware.xpadneo.enable = lib.mkForce false;

      # In-tree `xpad` ignores `GIP_CMD_ANNOUNCE` when an already-plugged Xbox One/Series
      # controller is powered on later. Load signed in-tree `usbmon` and run `xpad-gip-wake`
      # to detect `GIP_CMD_ANNOUNCE` on demand and rebind `xpad` automatically.
      boot.kernelModules = lib.mkIf cfg.xpadGipWake.enable ["usbmon"];
      systemd.services.xpad-gip-wake = lib.mkIf cfg.xpadGipWake.enable {
        description = "Auto-rebind in-tree xpad when a plugged-in Xbox GIP controller wakes up";
        wantedBy = ["multi-user.target"];
        after = ["systemd-modules-load.service"];
        serviceConfig = {
          ExecStart = lib.getExe xpad-gip-wake;
          Restart = "on-failure";
          RestartSec = 2;
          ProtectHome = true;
          ProtectSystem = "strict";
          PrivateTmp = true;
          PrivateNetwork = true;
          NoNewPrivileges = true;
          MemoryDenyWriteExecute = true;
          RestrictNamespaces = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          LockPersonality = true;
          CapabilityBoundingSet = ["CAP_DAC_OVERRIDE"];
        };
      };

      boot.kernelPackages = lib.mkForce eacKernelPackages;
      boot.kernelPatches = lib.mkForce [];
      boot.extraModulePackages = lib.mkForce [];
      boot.kernelParams = lib.mkAfter eacKernelParams;
      boot.kernel.sysctl."kernel.kexec_load_disabled" = 1;
    };

    environment.systemPackages = [
      cachyos-eac-boot-once
      cachyos-eac-verify
    ];
  };
}
