#!/usr/bin/env bash
# Build one ISO: Fedora's, with its installer (Anaconda) taken out and the Adamite image put in as a
# live system, which starts in niri and opens Adamite's installer. The installer downloads Adamite, or
# copies this same live system (experimental). Only Fedora's signed boot files are kept, untouched.
set -Eeuo pipefail

if [[ $# != 2 ]]; then
    echo 'Usage: bash build-iso.sh LOCAL_IMAGE OUTPUT.iso' >&2
    exit 2
fi
image=$1
output=$(realpath -m -- "$2")
repo=$(realpath -- "$(dirname -- "${BASH_SOURCE[0]}")/../..")

# The checksum was taken from Fedora's signed CHECKSUM file.
fedora_iso=Fedora-Everything-netinst-x86_64-45-1.4.iso
fedora_url=https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Everything/x86_64/iso/$fedora_iso
fedora_sha256=42abc36792f91575b2f541db19110cc661864819031e57cd5f5c9ec764ebbddf
tools=registry.fedoraproject.org/fedora:45@sha256:1f3e499c1c56be2d14e74f2c20583429e5d77371d3c79ad747e4f5025fddfc3d

# Everything stays next to the output, which needs about 20 GB. Fedora's ISO is kept for next time.
mkdir -p -- "${output%/*}"
cd -- "${output%/*}"
work=$(mktemp -d "$PWD/adamite-iso.XXXXXXXX")
suffix=${work##*.}
live=localhost/adamite-live-${suffix,,}  # image names are lowercase
trap 'rm -rf -- "$work"; podman rmi --ignore -- "$live" >/dev/null' EXIT

if ! sha256sum -c --status <<<"$fedora_sha256  $fedora_iso" 2>/dev/null; then
    curl -fsSL --retry 3 -o "$fedora_iso" "$fedora_url"
    sha256sum -c <<<"$fedora_sha256  $fedora_iso"
fi

ln -- "$fedora_iso" "$work/fedora.iso"
cp -- "$repo/keys/ublue.der" "$work/ublue.der"

# The live system is the image, packed into a squashfs, with its kernel and an initramfs that starts it
# from the ISO (files/fedora-bootc/live/Containerfile). Its files carry the container's SELinux label here,
# so each one gets the label the image's own policy gives its path instead. Its settings go next to it,
# for installing it from the ISO.
podman build --build-arg IMAGE="$image" --file "$repo/files/fedora-bootc/live/Containerfile" \
    --tag "$live" "$repo"
mkdir "$work/live"
podman image inspect --format '{{json .Config}}' "$image" > "$work/live/image-config.json"
podman run --rm -i --network=none --security-opt label=disable \
    --mount "type=image,src=$image,dst=/rootfs" --mount "type=image,src=$live,dst=/live" \
    --volume "$work:/work" "$live" bash -euo pipefail <<'LIVE'
kernel=$(ls /rootfs/usr/lib/modules)
cp "/rootfs/usr/lib/modules/$kernel/vmlinuz" /work/live/vmlinuz
cp "/live/usr/lib/modules/$kernel/initramfs-live.img" /work/live/initrd.img
python3 - <<'PY'
import fnmatch, glob, os, selinux, tomllib

# The image's kernel arguments, which bootc would add to an installed system's boot entry.
kargs = []
for path in sorted(glob.glob("/rootfs/usr/lib/bootc/kargs.d/*.toml")):
    with open(path, "rb") as file:
        kargs += tomllib.load(file)["kargs"]
with open("/work/live/kargs", "w") as file:
    file.write(" ".join(kargs))

# Left out of the squashfs, and empty in the image anyway. mksquashfs gets the same list, and must not
# get labels for them.
exclude = ["sysroot/*", "boot/*"]
with open("/work/exclude", "w") as file:
    file.write("\n".join(exclude) + "\n")

labels = selinux.selabel_open(selinux.SELABEL_CTX_FILE, None, 0)
with open("/work/labels", "w") as out:
    for top, dirs, files in os.walk("/rootfs"):
        path = top[len("/rootfs"):] or "/"
        # Each directory is labeled when the walk reaches it, but links to directories never are.
        links = [d for d in dirs if os.path.islink(os.path.join(top, d))]
        if path in ("/sysroot", "/boot"):  # kept, but empty
            dirs.clear()
        for name in [None] + files + links:
            full = path if name is None else os.path.join(path, name)
            if any(fnmatch.fnmatch(full[1:], pattern) for pattern in exclude):
                continue
            try:
                _, context = selinux.selabel_lookup(labels, full, os.lstat("/rootfs" + full).st_mode)
            except OSError:  # paths the policy labels <<none>>
                continue
            quoted = full.replace("\\", "\\\\").replace('"', '\\"')
            out.write(f'"{quoted}" x security.selinux={context}\n')
PY
mksquashfs /rootfs /work/live/squashfs.img -comp zstd -quiet -no-progress \
    -xattrs-exclude '^security\.selinux$' -pf /work/labels \
    -wildcards -ef /work/exclude
LIVE

# The boot menu is on the ISO twice, for BIOS and UEFI, and again in the UEFI boot partition. Its
# entries, which all start Fedora's installer, are replaced by the live system's.
podman run --rm -i --security-opt label=disable --volume "$work:/work" "$tools" bash -euo pipefail <<'TOOLS'
dnf -y -q install --setopt=install_weak_deps=False xorriso mtools python3
cd /work
xorriso -osirrox on -indev fedora.iso -extract_boot_images boot \
    -extract /EFI/BOOT/grub.cfg uefi.cfg -extract /boot/grub2/grub.cfg bios.cfg
chmod u+w uefi.cfg bios.cfg
python3 - uefi.cfg bios.cfg <<'PY'
import re, sys

kargs = open("live/kargs").read()
for path in sys.argv[1:]:
    menu = open(path).read()

    def change(pattern, new):
        global menu
        menu, count = re.subn(pattern, new, menu, count=1, flags=re.M)
        if count != 1:
            sys.exit(f"{path}: Fedora's boot menu changed, no {pattern!r}")

    label = re.search(r"^search .* -l '([^']+)'$", menu, re.M)[1]

    def live(title, extra=""):
        start = (f"linux /adamite-live/vmlinuz root=live:CDLABEL={label} rd.live.image rd.live.dir=adamite-live "
                f"rd.live.squashimg=squashfs.img rd.live.overlay.overlayfs=1 {kargs} "
                # There's no bootloader to update in a live system, and bootupd's service fails looking for one.
                f"systemd.mask=bootloader-update.service{extra}")
        boot = f"\t{start}\n\tinitrd /adamite-live/initrd.img\n"
        if path == "uefi.cfg":
            # With Secure Boot on, GRUB only loads the kernel once its key is enrolled. Until then, open
            # MokManager, Fedora's signed tool for that.
            boot = (f"\tif {start}; then\n\t\tinitrd /adamite-live/initrd.img\n\telse\n"
                    "\t\techo 'Secure Boot does not trust Adamite yet. In the next screen, choose Enroll key from disk,'\n"
                    "\t\techo 'open ADAMITE, pick ublue.der, confirm and reboot. You only do this once.'\n"
                    "\t\tsleep 10\n\t\tchainloader /EFI/BOOT/mmx64.efi\n\tfi\n")
        return f"menuentry '{title}' --class fedora --class gnu-linux --class gnu --class os {{\n{boot}}}\n"

    first = re.search(r"^(menuentry|submenu) ", menu, re.M)
    if not first:
        sys.exit(f"{path}: Fedora's boot menu changed, no menu entries")
    basic = "".join("\t" + line + "\n" for line in live("Adamite live in basic graphics mode", " nomodeset").splitlines())
    menu = menu[:first.start()] + live("Adamite live (niri)") + "submenu 'Troubleshooting -->' {\n" + basic + "}\n"
    change(r"^set default=.*", 'set default="0"')
    change(r"^set timeout=.*", "set timeout=5")
    open(path, "w").write(menu)
PY
! grep -q pxeboot uefi.cfg bios.cfg
mcopy -o -i boot/gpt_part2_efi.img uefi.cfg ::/EFI/BOOT/grub.cfg
# MokManager reads the key from the EFI partition: firmware can't read the rest of the ISO.
mcopy -o -i boot/gpt_part2_efi.img ublue.der ::/ublue.der
mlabel -i boot/gpt_part2_efi.img ::ADAMITE
# The squashfs can pass 4 GiB, ISO 9660's limit for a file below level 3.
xorriso -indev fedora.iso -outdev adamite.iso -compliance iso_9660_level=3 -boot_image any replay \
    -append_partition 2 C12A7328-F81F-11D2-BA4B-00A0C93EC93B boot/gpt_part2_efi.img \
    -update uefi.cfg /EFI/BOOT/grub.cfg -update bios.cfg /boot/grub2/grub.cfg \
    -rm /images/install.img -- -rm_r /images/pxeboot -- \
    -map ublue.der /ublue.der \
    -map live/image-config.json /adamite-live/image-config.json \
    -map live/vmlinuz /adamite-live/vmlinuz -map live/initrd.img /adamite-live/initrd.img \
    -map live/squashfs.img /adamite-live/squashfs.img
TOOLS

mv -- "$work/adamite.iso" "$output"
sha256sum -- "${output##*/}" | tee "$output.sha256"
