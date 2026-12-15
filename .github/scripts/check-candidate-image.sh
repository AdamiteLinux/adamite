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
printf '\nChecking the niri controller service\n'
test "$(systemctl --global is-enabled adamite-niri-gamepad.service)" = enabled
# With no controller it waits for one; 124 means timeout stopped it, not a crash.
status=0
as_user timeout 2 /usr/libexec/adamite-niri-gamepad || status=$?
test "$status" = 124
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
printf '\nChecking Sway with --validate\n'
as_user env WLR_BACKENDS=headless WLR_RENDERER=pixman sway --validate --config /etc/sway/config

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
