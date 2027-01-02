#!/usr/bin/env bash
# Fed to /bin/bash inside the exact candidate, not sourced on the runner.
set -Eeuo pipefail

bootc container lint

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
mkdir -m 0700 "$scratch/runtime" "$scratch/labwc"
chown -R 65534:65534 "$scratch"
export HOME=$scratch XDG_RUNTIME_DIR=$scratch/runtime

as_user() {
    setpriv --reuid 65534 --regid 65534 --clear-groups -- "$@"
}

printf '\nChecking Hyprland with --verify-config\n'
as_user Hyprland --verify-config --config /etc/xdg/hypr/hyprland.lua
printf '\nChecking hyprpm, without the plugin SDK or a compiler in the image\n'
as_user hyprpm --help
for package in adamite-hyprland-plugin-sdk gcc-c++; do
    if rpm -q "$package"; then
        echo "$package belongs in the Space that builds plugins, not in the image" >&2
        exit 1
    fi
done
printf '\nChecking niri with validate\n'
as_user niri validate --config /etc/niri/config.kdl
printf '\nChecking the controller service and the touch keyboard\n'
test "$(systemctl --global is-enabled adamite-gamepad.service)" = enabled
test -x /usr/bin/adamite-keyboard
# With no controller it waits for one; 124 means timeout stopped it, not a crash.
status=0
as_user env XDG_CURRENT_DESKTOP=niri timeout 2 /usr/libexec/adamite-gamepad || status=$?
test "$status" = 124
printf '\nChecking the disk password prompt is in the initramfs, with the text one as its fallback\n'
lsinitrd /usr/lib/modules/*/initramfs.img > "$scratch/initramfs"
for file in usr/bin/adamite-unlock usr/share/fonts/adwaita-sans-fonts/AdwaitaSans-Regular.ttf \
    sysinit.target.wants/adamite-unlock.path usr/bin/systemd-tty-ask-password-agent \
    systemd/system/systemd-ask-password-console.path; do
    grep -qF "$file" "$scratch/initramfs" || { echo "$file is missing from the initramfs" >&2; exit 1; }
done
if grep -F sysinit.target.wants/systemd-ask-password-console.path "$scratch/initramfs"; then
    echo 'Both password prompts would start' >&2
    exit 1
fi
printf '\nChecking distrobox is installed and toolbox is gone\n'
test -x /usr/bin/distrobox
if rpm -q toolbox; then echo "toolbox is still installed" >&2; exit 1; fi
printf '\nChecking Noctalia defaults and bundled overview search\n'
as_user noctalia config validate /usr/share/adamite/noctalia/config.toml
as_user noctalia plugins lint /usr/share/adamite/noctalia-plugins
test -x /usr/bin/gtk-launch
as_user env XDG_CURRENT_DESKTOP=niri /usr/bin/python3 \
    /usr/share/adamite/noctalia-plugins/overview-search/apps.py |
    /usr/bin/python3 -c '
import json, sys
ids = {app["id"] for app in json.load(sys.stdin)}
assert "foot.desktop" in ids, "Foot is missing"
assert not ids & {"footclient.desktop", "foot-server.desktop"}, "foot client or server is listed"'
printf '\nChecking the lock screen: ours is on in every session, and Noctalia has its own off\n'
test -x /usr/bin/adamite-lock
test -s /etc/pam.d/adamite-lock
# Without this file nobody could log in.
grep -qx 'service = "adamite-greeter"' /etc/greetd/config.toml
test -s /etc/pam.d/adamite-greeter
for unit in hyprland-session.target niri.service labwc-session.target; do
    test -L "/etc/systemd/user/$unit.wants/adamite-lock-watch.service"
done
/usr/bin/python3 -c '
import tomllib
config = tomllib.load(open("/usr/share/adamite/noctalia/config.toml", "rb"))
assert config["lockscreen"]["enabled"] is False'
printf '\nChecking the Nix socket, mount and directories for tmpfiles\n'
test "$(systemctl is-enabled nix-daemon.socket)" = enabled
test -d /nix/var/nix/daemon-socket && test -d /nix/var/nix/builds
systemd-analyze verify --man=no /usr/lib/systemd/system/nix.mount
for path in /nix/var/nix/daemon-socket/socket /var/lib/nix/var/nix/daemon-socket/socket; do
    [[ $(matchpathcon -n "$path") == *:var_run_t:* ]]
done
for path in /nix/store/x-y/bin/z /var/lib/nix/store/x-y/bin/z; do
    [[ $(matchpathcon -n "$path") == *:bin_t:* ]]
done
[[ $(matchpathcon -n /nix/var/nix/db) == *:var_lib_t:* ]]
printf '\nChecking the Nix GPU command and the NVIDIA Vulkan driver path it relies on\n'
bash -n /usr/bin/adamite-nix-gpu
test "$(systemctl is-enabled adamite-nix-gpu.timer)" = enabled
systemd-analyze verify --man=no /usr/lib/systemd/system/adamite-nix-gpu.{service,timer}
/usr/bin/python3 -c '
import ctypes, json
path = json.load(open("/usr/share/vulkan/icd.d/nvidia_icd.x86_64.json"))["ICD"]["library_path"]
assert path == "libGLX_nvidia.so.0", path
ctypes.CDLL(path)'
# The NVIDIA files adamite-nix-gpu copies by name.
version=$(modinfo -k "$(ls /usr/lib/modules)" -F version nvidia)
for lib in libEGL_nvidia.so.0 libGLX_nvidia.so.0 libnvidia-{allocator,encode,opticalflow}.so.1 libcuda.so.1 \
    libnvidia-{eglcore,glsi,glcore}.so."$version"; do
    test -e "/usr/lib64/$lib"
done
test -s /usr/share/glvnd/egl_vendor.d/10_nvidia.json
printf '\nChecking the Agent Nap USB service\n'
bash -n /usr/libexec/adamite-nap-usb
test "$(systemctl is-enabled adamite-nap-usb.service)" = static
systemd-analyze verify --man=no /usr/lib/systemd/system/adamite-nap-usb.service
test -s /usr/share/polkit-1/rules.d/50-adamite-nap.rules
command -v swayidle
printf '\nChecking Gaming Mode: its session, launchers and the tools they call\n'
# desktop-file-validate rejects every session file's DesktopNames, so check what the greeter reads.
grep -qx 'Exec=/usr/libexec/adamite-gamemode-session' /usr/share/wayland-sessions/gamemode.desktop
bash -n /usr/libexec/adamite-gamemode-session
bash -n /usr/libexec/adamite-gamemode-steam
/usr/bin/python3 /usr/libexec/adamite-gamemode-preflight --self-test
command -v gamescope mangoapp xprop flatpak busctl udiskie ibus-daemon hhd steamosctl switcherooctl
test -x /usr/libexec/steamos-manager
test -x /usr/libexec/vpower
test -s /usr/share/steamos-manager/devices/rog-ally-series.toml
test "$(systemctl is-enabled hhd.service)" = enabled
test "$(systemctl is-enabled switcheroo-control.service)" = enabled
# Without its service, as here, it must still run the command: Gaming Mode starts Steam through it.
test "$(switcherooctl launch echo started)" = started
test "$(systemctl is-enabled tlp.service)" = enabled
test "$(systemctl is-enabled tlp-pd.service)" = enabled
grep -qx "Environment=HHD_ADJ_DISABLE=1" /usr/lib/systemd/system/hhd.service.d/adamite.conf
udevadm verify /usr/lib/udev/rules.d/70-adamite-backlight.rules

printf '\nChecking the adamite command and its Install Bazaar entry\n'
# Its usage message exits 2, which pipefail would treat as a failure.
[[ $(adamite 2>&1 || true) == *'adamite install bazaar'* ]]
desktop-file-validate /usr/share/applications/adamite-install-bazaar.desktop
command -v adamite-gui
flatpak remotes --system --columns=name | grep -qx flathub
# The setup screen's libraries: GTK 4 and its X11 part through GObject introspection, and evdev.
/usr/bin/python3 -c 'import gi; gi.require_version("Gtk", "4.0"); gi.require_version("GdkX11", "4.0"); from gi.repository import Gtk, GdkX11; import evdev'

printf '\nChecking labwc with its headless compositor\n'
sh -n /etc/xdg/labwc/autostart
test -s /etc/xdg/labwc/rc.xml
test -s /usr/share/themes/noctalia/openbox-3/themerc
# labwc has no validate-only flag. Its session command runs only after compositor
# startup and ends the compositor when done. Keep autostart out of this parser
# test, since there is no user D-Bus, login, or PAM session in the container.
as_user env WLR_BACKENDS=headless WLR_HEADLESS_OUTPUTS=1 WLR_RENDERER=pixman \
    labwc --config /etc/xdg/labwc/rc.xml --config-dir "$scratch/labwc" \
    --session "touch $scratch/ready" 2>&1 | tee "$scratch/labwc.log"
test -f "$scratch/ready"
# labwc can emit errors and fall back to built-in defaults without exiting.
if grep -E 'parser error|\[([^]]*/)?(config/|common/(xml|parse)|action\.c:|theme\.c:)' "$scratch/labwc.log"; then
    echo 'The labwc parser reported configuration errors.' >&2
    exit 1
fi

printf '\nChecking the live system setup the ISO runs, here in this throwaway container\n'
test "$(systemctl is-enabled adamite-live-setup.service)" = enabled
command -v adamite-installer tar zstd nm-online
/usr/bin/python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' /usr/libexec/adamite-live-image
sh -n /usr/libexec/adamite-installer-live
/usr/libexec/adamite-live-setup
visudo --check --quiet
grep -qx '    skip-at-startup' /etc/niri/config.kdl
niri validate --config /etc/niri/config.kdl
grep -qx 'user = "liveuser"' /etc/greetd/config.toml
desktop-file-validate /home/liveuser/.config/autostart/install-adamite.desktop
test "$(stat -c %U /home/liveuser/.config /home/liveuser/.local/share/applications)" = "liveuser
liveuser"
