#!/usr/bin/env bash
# Build one installer ISO: Fedora's own, with ks.cfg and an Adamite image added. It does what
# Fedora's mkksiso does, except that mkksiso needs root. The signed boot files stay untouched.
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

# Everything stays next to the output, which needs about 9 GB. Fedora's ISO is kept for next time.
mkdir -p -- "${output%/*}"
cd -- "${output%/*}"
work=$(mktemp -d "$PWD/adamite-iso.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT

if ! sha256sum -c --status <<<"$fedora_sha256  $fedora_iso" 2>/dev/null; then
    curl -fsSL --retry 3 -o "$fedora_iso" "$fedora_url"
    sha256sum -c <<<"$fedora_sha256  $fedora_iso"
fi

cp -- "$repo/files/fedora-bootc/ks.cfg" "$work/"
# Repack the image with the chunkah it ships, because its lower layers still hold what later steps
# deleted, like Fedora's kernel. /sysroot is only a second copy of Fedora's files for ostree, and
# the dropped labels describe that copy.
podman run --rm --network=none --security-opt label=disable \
    --mount "type=image,src=$image,dst=/rootfs" --volume "$work:/work" \
    --env CHUNKAH_CONFIG_STR="$(podman image inspect --format '{{json .Config}}' "$image")" \
    "$image" chunkah build --rootfs /rootfs --prune /sysroot/ --compressed \
    --label ostree.commit- --label ostree.final-diffid- --label ostree.linux- \
    --label rpmostree.inputhash- --output oci:/work/adamite --tag adamite
ln -- "$fedora_iso" "$work/fedora.iso"

# The boot menu is on the ISO twice, for BIOS and UEFI, and again in the UEFI boot partition.
# The last step renews the checksum that "Test this media" compares.
podman run --rm -i --security-opt label=disable --volume "$work:/work" "$tools" bash -euo pipefail <<'TOOLS'
dnf -y -q install --setopt=install_weak_deps=False xorriso mtools isomd5sum
cd /work
xorriso -osirrox on -indev fedora.iso -extract_boot_images boot \
    -extract /EFI/BOOT/grub.cfg uefi.cfg -extract /boot/grub2/grub.cfg bios.cfg
chmod u+w uefi.cfg bios.cfg
sed -i -E '/inst\.rescue/!s|inst\.stage2=(\S+)|& inst.ks=\1:/ks.cfg|' uefi.cfg bios.cfg
grep -q 'inst\.ks=' uefi.cfg
grep -q 'inst\.ks=' bios.cfg
mcopy -o -i boot/gpt_part2_efi.img uefi.cfg ::/EFI/BOOT/grub.cfg
xorriso -indev fedora.iso -outdev adamite.iso -boot_image any replay \
    -append_partition 2 C12A7328-F81F-11D2-BA4B-00A0C93EC93B boot/gpt_part2_efi.img \
    -update uefi.cfg /EFI/BOOT/grub.cfg -update bios.cfg /boot/grub2/grub.cfg \
    -map ks.cfg /ks.cfg -map adamite /adamite
implantisomd5 --force adamite.iso
checkisomd5 adamite.iso
TOOLS

mv -- "$work/adamite.iso" "$output"
sha256sum -- "${output##*/}" | tee "$output.sha256"
