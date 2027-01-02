#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $# != 2 || $EUID != 0 ]]; then
    echo 'Usage: sudo bash validate-candidate.sh LOCAL_IMAGE ARTIFACT_DIR' >&2
    exit 2
fi
if [[ $(uname -m) != x86_64 || ! -r /dev/kvm || ! -w /dev/kvm ]]; then
    echo 'Candidate validation requires x86_64 and access to /dev/kvm.' >&2
    exit 2
fi
for command in podman qemu-system-x86_64 python3 losetup Xvfb xdotool; do
    command -v "$command" >/dev/null || { echo "Missing prerequisite: $command" >&2; exit 2; }
done

scripts=$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")
umask 022
mkdir -p -- "$2"
artifacts=$(realpath -- "$2")
# Keep the sparse disk and private sockets out of the upload directory. TMPDIR
# can point at a larger runner filesystem; Unix sockets need a short pathname.
work=$(mktemp -d "${TMPDIR:-/tmp}/adamite.XXXXXXXX")
container=${work##*/}
cleanup() {
    local status=$? device devices
    timeout --kill-after=5s 30s podman rm -f --ignore "$container-lint" "$container-unlock" "$container-install" >/dev/null || status=1
    if [[ -f $work/candidate.raw ]]; then
        devices=$(losetup --noheadings --output NAME --associated "$work/candidate.raw") || status=1
        for device in $devices; do
            [[ $device =~ ^/dev/loop[0-9]+$ ]] && losetup --detach "$device" || status=1
        done
    fi
    rm -rf -- "$work" || status=1
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
rm -f -- "$artifacts/unlock.png" "$artifacts/unlock-serial.log" "$artifacts/niri.png" "$artifacts/failed.png" \
    "$artifacts/guest-journal.log" "$artifacts/guest-wallet.log" "$artifacts/serial.log" "$artifacts/qemu.log" \
    "$artifacts/install.log" "$artifacts/image-checks.log" "$artifacts/desktop-checks.log"

# Resolve the local tag exactly once. Both Podman invocations and bootc's source
# transport use that immutable local image ID; no registry fetch or push.
image=$(podman image inspect --format '{{.Id}}' -- "$1")
id=${image#sha256:}
[[ $id =~ ^[0-9a-f]{64}$ ]] || { echo 'Expected one Podman image ID.' >&2; exit 2; }
{
    echo "Validating local image $id"
    # Fedora's sway carries cap_sys_nice as a file capability. Without it in the
    # container's bounding set, the kernel refuses to exec sway at all.
    timeout --kill-after=10s 2m podman run --rm --name "$container-lint" --pull=never \
        --network=none --cap-add=SYS_NICE -i --entrypoint /bin/bash "$id" -s < "$scripts/check-candidate-image.sh"
} 2>&1 | tee "$artifacts/image-checks.log"

# A small encrypted disk for the candidate's own kernel and initramfs to unlock. What's on it only
# says that it started. Its key looks like the installer's recovery keys.
mkdir "$work/unlock"
timeout --kill-after=10s 3m podman run --rm --name "$container-unlock" --pull=never --network=none \
    --security-opt label=disable -v "$work/unlock":/unlock -i --entrypoint /bin/bash "$id" -euo pipefail <<'EOF'
cp /usr/lib/modules/*/vmlinuz /usr/lib/modules/*/initramfs.img /unlock/
root=$(mktemp -d)
mkdir -p "$root"/{usr/bin,usr/lib/systemd,etc,dev,proc,sys,run,var,tmp}
ln -s usr/bin usr/lib "$root/"
cp /usr/bin/busybox "$root/usr/bin/"
echo ID=check | tee "$root/usr/lib/os-release" > "$root/etc/os-release"
printf '#!/usr/bin/busybox sh\necho UNLOCKED-AND-STARTED > /dev/ttyS0\nexec /usr/bin/busybox sleep 600\n' > "$root/usr/lib/systemd/systemd"
chmod 0755 "$root/usr/lib/systemd/systemd"
cd /unlock
truncate -s 96M disk.raw
mkfs.ext4 -q -d "$root" disk.raw 64M
python3 -c 'import secrets; print("-".join("".join(secrets.choice("cbdefghijklnrtuv") for _ in range(8)) for _ in range(8)), end="")' > key
chmod 0600 key
# Fewer iterations than real disks have, since the key is random and only for this.
cryptsetup reencrypt --encrypt --type luks2 --reduce-device-size 32M --pbkdf pbkdf2 \
    --pbkdf-force-iterations 1000 --batch-mode --key-file key disk.raw
cryptsetup luksUUID disk.raw > uuid
EOF

# bootc's documented --via-loopback path is given a new regular file, never a
# host disk or an arbitrary path from CI. The installed VM has no network card.
# Anatase ships no bootc install config, so name the filesystem its installs use.
# On this test disk only: boot without the greeter so the harness can add its
# user first, then start the greeter once; and mask KDE's first-run wizard,
# which would otherwise autologin into its setup account.
truncate -s 32G "$work/candidate.raw"
graphroot=$(podman info --format '{{.Store.GraphRoot}}')
storage_driver=$(podman info --format '{{.Store.GraphDriverName}}')
timeout --kill-after=30s 20m podman run --rm --name "$container-install" --pull=never \
    --privileged --pid=host --ipc=host --network=none --security-opt label=type:unconfined_t \
    -v /dev:/dev -v "$graphroot":/var/lib/containers/storage -v "$work":/candidate \
    --entrypoint bootc "$id" install to-disk --generic-image --via-loopback --filesystem btrfs \
    --source-imgref "containers-storage:[$storage_driver@/var/lib/containers/storage]@$id" \
    --target-imgref localhost/adamite-candidate:vm --skip-fetch-check \
    --karg=console=tty0 --karg=console=ttyS0,115200n8 --karg=systemd.debug_shell=ttyS1 \
    --karg=systemd.unit=multi-user.target --karg=systemd.mask=plasma-setup.service \
    /candidate/candidate.raw 2>&1 | tee "$artifacts/install.log"

# Bound every wait inside the harness, with a final watchdog for the whole VM.
timeout --kill-after=15s 12m python3 "$scripts/check-candidate-desktop.py" "$work" "$artifacts" \
    2>&1 | tee "$artifacts/desktop-checks.log"

echo 'For the Brave credential round trip and live screen-sharing checks, see “Checking a release” in readme.md.'
