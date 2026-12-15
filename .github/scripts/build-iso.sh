#!/usr/bin/env bash
# Build one ISO: Fedora's own, with a live Adamite added that starts in niri and opens Adamite's
# installer, and with Fedora's installer, ks.cfg and the Adamite image to install kept as the second
# choice. It does what Fedora's mkksiso does, except that mkksiso needs root. Fedora's signed boot
# files stay untouched.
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

cp -- "$repo/files/fedora-bootc/ks.cfg" "$work/"
ln -- "$fedora_iso" "$work/fedora.iso"
# Repack the image with the chunkah it ships, because its lower layers still hold what later steps
# deleted, like Fedora's kernel. /sysroot is only a second copy of Fedora's files for ostree, and
# the dropped labels describe that copy.
podman run --rm --network=none --security-opt label=disable \
    --mount "type=image,src=$image,dst=/rootfs" --volume "$work:/work" \
    --env CHUNKAH_CONFIG_STR="$(podman image inspect --format '{{json .Config}}' "$image")" \
    "$image" chunkah build --rootfs /rootfs --prune /sysroot/ --compressed \
    --label ostree.commit- --label ostree.final-diffid- --label ostree.linux- \
    --label rpmostree.inputhash- --output oci:/work/adamite --tag adamite

# The live system: files/fedora-bootc/live/Containerfile on top of the image, packed into a squashfs
# that the live initramfs starts. Its files carry the container's SELinux label here, so each one gets
# the label the image's own policy gives its path instead. Neither initramfs is needed inside it.
podman build --build-arg IMAGE="$image" --file "$repo/files/fedora-bootc/live/Containerfile" \
    --tag "$live" "$repo"
podman run --rm -i --network=none --security-opt label=disable \
    --mount "type=image,src=$live,dst=/rootfs" --volume "$work:/work" "$live" bash -euo pipefail <<'LIVE'
mkdir /work/live
kernel=$(ls /rootfs/usr/lib/modules)
cp "/rootfs/usr/lib/modules/$kernel/vmlinuz" /work/live/vmlinuz
cp "/rootfs/usr/lib/modules/$kernel/initramfs-live.img" /work/live/initrd.img
python3 - <<'PY'
import fnmatch, glob, os, selinux, tomllib

# The image's kernel arguments, which bootc would add to an installed system's boot entry.
kargs = []
for path in sorted(glob.glob("/rootfs/usr/lib/bootc/kargs.d/*.toml")):
    with open(path, "rb") as file:
        kargs += tomllib.load(file)["kargs"]
with open("/work/live/kargs", "w") as file:
    file.write(" ".join(kargs))

# Left out of the squashfs. mksquashfs gets the same list, and must not get labels for them.
exclude = ["sysroot/*", "boot/*", "usr/lib/modules/*/initramfs*.img"]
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

# The boot menu is on the ISO twice, for BIOS and UEFI, and again in the UEFI boot partition. The live
# system becomes the first entry. Fedora's installer entries, except for rescue, get ks.cfg.
# The last step renews the checksum that "Test this media" compares.
podman run --rm -i --security-opt label=disable --volume "$work:/work" "$tools" bash -euo pipefail <<'TOOLS'
dnf -y -q install --setopt=install_weak_deps=False xorriso mtools isomd5sum python3
cd /work
xorriso -osirrox on -indev fedora.iso -extract_boot_images boot \
    -extract /EFI/BOOT/grub.cfg uefi.cfg -extract /boot/grub2/grub.cfg bios.cfg
chmod u+w uefi.cfg bios.cfg
sed -i -E '/inst\.rescue/!s|inst\.stage2=(\S+)|& inst.ks=\1:/ks.cfg|' uefi.cfg bios.cfg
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
    live = (f"menuentry 'Adamite live (niri)' --class fedora --class gnu-linux --class gnu --class os {{\n"
            f"\tlinux /adamite-live/vmlinuz root=live:CDLABEL={label} rd.live.image rd.live.dir=adamite-live "
            f"rd.live.squashimg=squashfs.img rd.live.overlay.overlayfs=1 {kargs}\n"
            f"\tinitrd /adamite-live/initrd.img\n}}\n")
    change(r"^(?=menuentry 'Install Fedora \d+')", live.replace("\\", "\\\\"))
    change(r"^menuentry 'Install Fedora \d+'", "menuentry \"Install with Fedora's installer\"")
    change(r"^menuentry 'Test this media & install Fedora \d+'",
           "menuentry \"Test this media & install with Fedora's installer\"")
    change(r"^set default=.*", 'set default="0"')
    change(r"^set timeout=.*", "set timeout=5")
    open(path, "w").write(menu)
PY
grep -q 'inst\.ks=' uefi.cfg
grep -q 'inst\.ks=' bios.cfg
mcopy -o -i boot/gpt_part2_efi.img uefi.cfg ::/EFI/BOOT/grub.cfg
# The squashfs can pass 4 GiB, ISO 9660's limit for a file below level 3.
xorriso -indev fedora.iso -outdev adamite.iso -compliance iso_9660_level=3 -boot_image any replay \
    -append_partition 2 C12A7328-F81F-11D2-BA4B-00A0C93EC93B boot/gpt_part2_efi.img \
    -update uefi.cfg /EFI/BOOT/grub.cfg -update bios.cfg /boot/grub2/grub.cfg \
    -map ks.cfg /ks.cfg -map adamite /adamite \
    -map live/vmlinuz /adamite-live/vmlinuz -map live/initrd.img /adamite-live/initrd.img \
    -map live/squashfs.img /adamite-live/squashfs.img
implantisomd5 --force adamite.iso
checkisomd5 adamite.iso
TOOLS

mv -- "$work/adamite.iso" "$output"
sha256sum -- "${output##*/}" | tee "$output.sha256"
