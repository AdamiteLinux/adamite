#!/usr/bin/env python3
"""Boot the installed candidate and drive the real greeter and locks via QMP."""

import base64
import json
import os
from pathlib import Path
import secrets
import shlex
import signal
import socket
import subprocess
import sys
import time

from PIL import ImageGrab


USER = "adamite-check"
WIDTH, HEIGHT = 1600, 900


def wait_for(description, seconds, probe):
    deadline = time.monotonic() + seconds
    detail = ""
    while time.monotonic() < deadline:
        ready, detail = probe()
        if ready:
            return detail
        time.sleep(1)
    raise RuntimeError(f"Timed out waiting for {description}: {detail.strip()}")


def connect(address, vm):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline and vm.poll() is None:
        with_socket = socket.socket(socket.AF_UNIX)
        try:
            with_socket.connect(str(address))
            return with_socket
        except (FileNotFoundError, ConnectionRefusedError):
            with_socket.close()
            time.sleep(0.2)
    raise RuntimeError(f"QEMU did not open {address.name}; see qemu.log")


class Machine:
    def __init__(self, qmp, serial, artifacts, display):
        qmp.settimeout(12)
        self.qmp = qmp
        self.messages = qmp.makefile("rb")
        self.serial = serial
        self.artifacts = artifacts
        self.display = display
        self.serial_buffer = b""
        if "QMP" not in json.loads(self.messages.readline()):
            raise RuntimeError("Invalid QMP greeting")
        self.monitor("qmp_capabilities")

    def close(self):
        self.messages.close()

    def monitor(self, command, **arguments):
        self.qmp.sendall(json.dumps({"execute": command, "arguments": arguments}).encode() + b"\n")
        while message := self.messages.readline():
            result = json.loads(message)
            if "error" in result:
                raise RuntimeError(f"QMP {command}: {result['error']['desc']}")
            if "return" in result:
                return result["return"]
        raise RuntimeError("QEMU closed QMP")

    def key(self, *qcodes):
        self.monitor("send-key", keys=[{"type": "qcode", "data": k} for k in qcodes], **{"hold-time": 45})
        time.sleep(0.08)

    def password(self, password):
        # A modifier wakes the stock greeter/locker without entering a character.
        self.key("shift")
        time.sleep(1.5)
        # Clear whatever an earlier attempt or a key typed mid-animation left.
        self.key("ctrl", "a")
        self.key("backspace")
        for key in password:
            self.key(key)
        self.key("ret")

    def screenshot(self, name):
        # QMP can't read back a virgl scanout; grab the X screen QEMU draws in.
        image = ImageGrab.grab(xdisplay=self.display)
        image.save(self.artifacts / name)
        return image

    def serial_line(self, deadline):
        while b"\n" not in self.serial_buffer:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("guest serial response")
            self.serial.settimeout(remaining)
            chunk = self.serial.recv(16384)
            if not chunk:
                raise RuntimeError("QEMU closed the guest serial socket")
            self.serial_buffer += chunk
        line, self.serial_buffer = self.serial_buffer.split(b"\n", 1)
        return line.rstrip(b"\r")

    def run(self, script, seconds=15):
        """Send a single shell line (< tty limit) and read only framed output."""
        token = secrets.token_hex(8)
        begin = f"begin_{token}"
        end = f"end_{token}:"
        payload = base64.b64encode(script.encode()).decode()
        line = (
            f"stty -echo; printf '\\n%s\\n' {begin}; "
            f"printf %s {shlex.quote(payload)} | base64 -d | "
            f"timeout -k 2 {seconds} bash -e -o pipefail; "
            f"rc=$?; printf '\\n%s%s\\n' {end} \"$rc\"\r"
        ).encode()
        if len(line) >= 4096:
            raise ValueError("Guest command exceeds the serial tty line limit")
        self.serial.settimeout(3)
        self.serial.sendall(line)
        deadline = time.monotonic() + seconds + 3
        output = []
        started = False
        while True:
            record = self.serial_line(deadline)
            if record.startswith(end.encode()):
                status = int(record[len(end):])
                return status, b"\n".join(output).decode(errors="replace").strip()
            if started:
                output.append(record)
            elif record == begin.encode():
                started = True

    def check(self, description, script, seconds=15):
        status, output = self.run(script, seconds)
        if status:
            raise RuntimeError(f"{description} (guest exit {status}): {output}")
        print(f"{description}{': ' + output if output else ''}", flush=True)
        return output

    def ready(self, description, script, seconds=90):
        def probe():
            status, output = self.run(script)
            return status == 0, output or f"guest exit {status}"

        output = wait_for(description, seconds, probe)
        print(description, flush=True)
        return output

    def boot(self):
        def probe():
            try:
                status, output = self.run("systemctl is-active --quiet systemd-logind.service", 2)
                return status == 0, output
            except TimeoutError:
                return False, "no reply on the guest-only debug serial console"

        wait_for("booted guest and logind", 180, probe)


# Execute against the actual user's already-running Wayland session. setpriv
# avoids opening a second PAM/logind session or triggering the KWallet PAM hook.
USER_ENV = f"""
uid=$(id -u {USER})
home=$(getent passwd {USER} | cut -d: -f6)
runtime=/run/user/$uid
as_user() {{
    setpriv --reuid "$uid" --regid "$(id -g {USER})" --init-groups -- env \\
        HOME="$home" USER={USER} LOGNAME={USER} XDG_RUNTIME_DIR="$runtime" \\
        DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime/bus" "$@"
}}
"""

NIRI_ENV = USER_ENV + """
niri_msg() {
    # A glob, not find: root can't read the user's document portal mount.
    local socket
    for socket in "$runtime"/niri.*.sock; do
        if [[ -S $socket ]]; then
            as_user env NIRI_SOCKET="$socket" niri msg --json "$@"
            return
        fi
    done
    return 1
}
noctalia_msg() {
    # Noctalia names its IPC socket after the Wayland display it runs on.
    local socket display
    for socket in "$runtime"/noctalia-wayland-*.sock; do
        if [[ -S $socket ]]; then
            display=${socket#"$runtime"/noctalia-}
            as_user env WAYLAND_DISPLAY="${display%.sock}" noctalia msg "$@"
            return
        fi
    done
    return 1
}
"""


# Plugs in a virtual controller as root, presses the left stick in (L3), then unplugs it. udev gives the
# logged-in session access to it, as it would to a real controller.
CONTROLLER_L3 = """
/usr/bin/python3 - <<'PY'
import time
from evdev import AbsInfo, UInput, ecodes as e
axis = AbsInfo(0, -32768, 32767, 16, 128, 0)
pad = UInput({e.EV_KEY: [e.BTN_SOUTH, e.BTN_EAST, e.BTN_THUMBL],
              e.EV_ABS: [(e.ABS_X, axis), (e.ABS_Y, axis)]}, name="Adamite check controller")
time.sleep(3)  # udev's ACL, then the service opening it
for value in (1, 0):
    pad.write(e.EV_KEY, e.BTN_THUMBL, value)
    pad.syn()
time.sleep(1)
pad.close()
print("pressed L3")
PY
"""

# Read-only snapshot for the artifacts; listing wallets never opens one.
WALLET_STATE = USER_ENV + """
ls -la "$home/.local/share/kwalletd" 2>&1 || true
cat "$home/.config/kwalletrc" 2>&1 || true
as_user busctl --user --timeout=3s list --no-pager 2>&1 | grep -i -E 'wallet|secret' || true
as_user busctl --user --timeout=5s call org.kde.kwalletd6 /modules/kwalletd6 org.kde.KWallet wallets 2>&1 || true
"""


def desktop_session(vm, service, seconds=90):
    return vm.ready("Active password-authenticated Wayland desktop on seat0", f"""
        session=$(loginctl show-seat seat0 -p ActiveSession --value)
        test -n "$session"
        test "$(loginctl show-session "$session" -p Name --value)" = {USER}
        test "$(loginctl show-session "$session" -p Service --value)" = {service}
        test "$(loginctl show-session "$session" -p Type --value)" = wayland
        echo "$session"
    """, seconds)


def login(vm, service, password, attempts=3):
    # Synthetic keys can still be lost while the greeter's view is settling, so
    # retry a login that started no session; a real PAM fault fails every time.
    for attempt in range(1, attempts + 1):
        greeter(vm, service)
        vm.password(password)
        try:
            return desktop_session(vm, service, 30 if attempt < attempts else 90)
        except RuntimeError:
            if attempt == attempts:
                raise
            print(f"Login attempt {attempt} started no session; typing the password again", flush=True)


def greeter(vm, service):
    vm.ready(f"{service} greeter on the VM display", f"""
        systemctl is-active --quiet display-manager.service
        session=$(loginctl show-seat seat0 -p ActiveSession --value)
        test -n "$session"
        test "$(loginctl show-session "$session" -p Name --value)" = {service}
        test "$(loginctl show-session "$session" -p Class --value)" = greeter
    """)
    # The greeter's session exists before the QML view accepts input.
    time.sleep(3)


def plasma_lock(vm, password):
    saver = "as_user busctl --user --timeout=5s call org.freedesktop.ScreenSaver /ScreenSaver org.freedesktop.ScreenSaver"
    vm.check("Locking Plasma through its screen locker", USER_ENV + f"{saver} Lock")
    vm.ready("Plasma lock screen active", USER_ENV + f"test \"$({saver} GetActive)\" = 'b true'", 25)
    vm.password("wrong" + password)
    time.sleep(3)
    vm.check("Plasma rejected the incorrect unlock password", USER_ENV + f"test \"$({saver} GetActive)\" = 'b true'")
    vm.password(password)
    vm.ready("Plasma unlocked with the account password", USER_ENV + f"test \"$({saver} GetActive)\" = 'b false'", 25)


def wallet_open(vm, desktop):
    # ksecretd holds the wallet PAM opened; ask its Secret Service, since the
    # kwalletd6 shim reports a new, empty wallet as closed. Reading these
    # properties never prompts or unlocks.
    vm.ready(f"{desktop}: login made the KWallet available without a prompt", USER_ENV + """
        collection() {
            as_user busctl --user --timeout=6s get-property org.freedesktop.secrets \\
                /org/freedesktop/secrets/aliases/default org.freedesktop.Secret.Collection "$1"
        }
        test "$(collection Label)" = 's "kdewallet"'
        test "$(collection Locked)" = 'b false'
    """, 35)


def brave(vm, desktop):
    vm.check(f"{desktop}: starting installed Brave Origin on Wayland", USER_ENV + """
        test -x /var/opt/brave.com/brave-origin/brave-origin
        as_user systemd-run --user --quiet --collect --unit=adamite-candidate-brave \\
            /usr/bin/brave-origin --ozone-platform=wayland --no-first-run --no-default-browser-check about:blank
    """)
    vm.ready(f"{desktop}: the running Brave executable received the KWallet 6 backend from its launcher", USER_ENV + """
        # The package launcher may wrap rather than exec the browser. Inspect
        # the real browser process in the transient service, not the shell.
        group=$(as_user systemctl --user show adamite-candidate-brave -p ControlGroup --value)
        test -n "$group"
        for pid in $(cat "/sys/fs/cgroup$group/cgroup.procs"); do
            if [[ $(readlink "/proc/$pid/exe") == /usr/lib/opt/brave.com/brave-origin/brave ]] &&
                tr '\\0' '\\n' < "/proc/$pid/cmdline" | grep -Fx -- --password-store=kwallet6; then
                exit 0
            fi
        done
        exit 1
    """, 35)


def nix(vm):
    # The VM has no network, so add a local file instead of fetching from nixpkgs.
    # A normal user can't write /nix, so this goes through nix-daemon.
    vm.check("Nix: /nix is /var/lib/nix and its tmpfiles rules ran cleanly", """
        systemctl is-active --quiet nix.mount
        test "$(stat -c %d:%i /nix)" = "$(stat -c %d:%i /var/lib/nix)"
        # Before any client runs: flake commands open the store before the daemon.
        test "$(stat -c '%a %U %G' /nix/store)" = '1775 root nixbld'
        if journalctl -b -o cat --no-pager -u systemd-tmpfiles-setup.service | grep -F /nix; then
            exit 1
        fi
    """)
    vm.check("Nix: a normal user adds to the store and evaluates through the daemon", USER_ENV + """
        file=$(mktemp)
        echo adamite > "$file"
        chmod 0644 "$file"
        path=$(cd / && as_user nix-store --add "$file")
        rm -f "$file"
        test "$(cat "$path")" = adamite
        as_user nix-store --verify-path "$path"
        test "$(cd / && as_user nix eval --raw --expr '"ok"')" = ok
        systemctl is-active --quiet nix-daemon.socket
        echo "$path"
    """, 60)
    # Builds run in the daemon's sandbox, whose /bin/sh comes from the host; it has no cat.
    vm.check("Nix: a normal user builds a derivation in the sandbox", USER_ENV + r"""
        out=$(cd / && as_user nix build --no-link --print-out-paths --impure --expr '
            derivation { name = "adamite-sandbox"; system = builtins.currentSystem;
              builder = "/bin/sh"; args = ["-c" "while read l; do echo $l; done < /proc/self/uid_map > $out"]; }')
        cat "$out"
    """, 60)
    # The store is labeled bin_t, so systemd may start a program from it as a service.
    vm.check("Nix: a system service runs a program from the store", USER_ENV + """
        file=$(mktemp -d)/nix-service-probe
        printf '#!/bin/sh\\nexit 42\\n' > "$file"
        chmod 0755 "$file"
        chmod 0755 "$(dirname "$file")"
        path=$(cd / && as_user nix-store --add "$file")
        rm -rf "$(dirname "$file")"
        ls -Z "$path"
        [[ $(stat -c %C "$path") == *:bin_t:* ]]
        # The checks run in the debug shell, whose serial tty --pipe can't hand over,
        # so the probe reports through its exit status: 42 means it ran, 203 it couldn't.
        rc=0
        systemd-run --collect --wait --quiet --unit=adamite-nix-probe "$path" || rc=$?
        if [[ $rc != 42 ]]; then
            echo "systemd-run exited $rc"
            journalctl -b -o cat --no-pager -u adamite-nix-probe.service | tail -n 5
            exit 1
        fi
    """, 60)
    # "unix" also contains "nix", so match Nix commands and paths only. systemd shows
    # a command it's about to start as "(name)".
    vm.check("Nix: SELinux denied nothing", """
        if { cat /var/log/audit/audit.log 2>/dev/null || true; journalctl -b -o cat --no-pager; } |
            grep -E 'avc: +denied' | grep -E 'comm="\\(?nix|/nix/|/var/lib/nix'; then
            exit 1
        fi
    """, 30)


def desktops(vm):
    vm.boot()
    vm.check("Booted the Adamite bootc deployment", """
        . /etc/os-release
        test "$NAME" = Adamite
        bootc status
    """)
    service = vm.check("Candidate display manager", """
        unit=$(systemctl show display-manager.service -p Id --value)
        case "$unit" in plasmalogin.service|sddm.service) echo "${unit%.service}";; *) exit 1;; esac
    """)
    password = secrets.token_hex(8)
    # Test-only user, on the installed disk only. The test disk boots to
    # multi-user.target, so the stock greeter first starts with this account
    # already present; don't enable autologin.
    vm.check("Creating the disposable guest account before the greeter starts", f"""
        ! systemctl is-active --quiet display-manager.service
        # Test disk only: log KWallet's PAM unlock so wallet failures show why.
        mkdir -p /etc/xdg/QtProject
        printf '[Rules]\\nkf.wallet*.debug=true\\n' > /etc/xdg/QtProject/qtlogging.ini
        useradd --create-home --comment Adamite {USER}
        printf '%s:%s\\n' {USER} {password} | chpasswd
        systemctl start --no-block graphical.target
    """, 25)
    nix(vm)
    plasma = login(vm, service, password)
    vm.ready("Plasma finished starting, with KWin and Adamite's look and feel", USER_ENV + """
        test -S "$runtime/bus"
        # Startup is done once the splash exits; testing earlier races it.
        as_user systemctl --user is-active --quiet plasma-workspace.target
        splash=$(as_user systemctl --user show plasma-ksplash.service -p ActiveState --value)
        [[ $splash != activating && $splash != active ]]
        as_user busctl --user --timeout=5s status org.kde.plasmashell >/dev/null
        as_user busctl --user --timeout=5s status org.kde.KWin >/dev/null
        if pgrep -u "$uid" -x noctalia; then
            echo 'Noctalia must not run in Plasma.'
            exit 1
        fi
        config() { as_user systemd-run --user --quiet --pipe --wait --collect kreadconfig6 --file kdeglobals "$@"; }
        look=$(config --group KDE --key LookAndFeelPackage)
        scheme=$(config --group General --key ColorScheme)
        case "$look:$scheme" in
            org.adamite.adamite.desktop:AdamiteDark|org.adamite.adamitelight.desktop:AdamiteLight) ;;
            *) printf 'Unexpected look and feel: %s / %s\\n' "$look" "$scheme"; exit 1;;
        esac
    """)
    vm.ready("Plasma: the panel pins Brave Origin, Dolphin and foot", USER_ENV + """
        launchers=applications:brave-origin.desktop,applications:org.kde.dolphin.desktop,applications:foot.desktop
        grep -Fqx "launchers=$launchers" "$home/.config/plasma-org.kde.plasma.desktop-appletsrc"
    """, 30)
    plasma_lock(vm, password)
    time.sleep(1)
    image = vm.screenshot("plasma.png")
    # A drawn desktop has a wallpaper; a blank or text screen has few colours.
    if image.getcolors(256) is not None:
        raise RuntimeError("The Plasma screenshot is nearly blank; the VM's 3D display may not be drawing")
    print(f"Captured the unlocked Plasma desktop ({image.width}x{image.height})", flush=True)
    wallet_open(vm, "Plasma")
    brave(vm, "Plasma")
    vm.ready("Plasma: the live ScreenCast portal advertises monitor capture", USER_ENV + """
        types=$(as_user busctl --user --timeout=8s get-property org.freedesktop.portal.Desktop \\
            /org/freedesktop/portal/desktop org.freedesktop.portal.ScreenCast AvailableSourceTypes)
        test "${types%% *}" = u
        test $(( ${types#* } & 1 )) -eq 1
    """, 35)

    vm.check("Ending Plasma and preselecting niri in the real greeter", f"""
        systemctl stop display-manager.service
        if loginctl show-session {shlex.quote(plasma)} >/dev/null 2>&1; then
            loginctl terminate-session {shlex.quote(plasma)}
        fi
        # Do not reuse the retired session's graphical environment or wallet.
        if systemctl is-active --quiet user@$(id -u {USER}).service; then
            loginctl terminate-user {USER}
            systemctl stop user@$(id -u {USER}).service
        fi
        # The greeter's compositor is a user service of its own account and
        # outlives the display manager; stop it so the new greeter gets the display.
        systemctl stop "user@$(id -u {service}).service"
        test -r /usr/share/wayland-sessions/niri.desktop
        if [[ {service} == plasmalogin ]]; then
            greeter_home=$(getent passwd plasmalogin | cut -d: -f6)
            rm -f "$greeter_home/.local/state/plasma-login-greeterstaterc" \\
                  "$greeter_home/.config/plasma-login-greeterstaterc"
            kwriteconfig6 --file /etc/plasmalogin.conf --group Greeter --key PreselectedSession niri.desktop
        else
            greeter_home=$(getent passwd sddm | cut -d: -f6)
            printf '[Last]\\nUser=%s\\nSession=niri.desktop\\n' {USER} > "$greeter_home/state.conf"
            chown sddm: "$greeter_home/state.conf"
        fi
        systemctl start --no-block display-manager.service
    """, 60)
    niri = login(vm, service, password)
    if niri == plasma:
        raise RuntimeError("Greeter reused the old Plasma session")
    vm.ready("niri is displaying the live Noctalia bar with Adamite's defaults", NIRI_ENV + """
        as_user systemctl --user is-active --quiet niri.service
        as_user systemctl --user is-active --quiet noctalia.service
        test ! -e "$home/.config/niri/config.kdl"
        niri_msg layers | grep -F 'noctalia-bar'
        noctalia_msg config-get theme.custom_palette | grep -F Adamite
        test "$(noctalia_msg config-get shell.setup_wizard_enabled)" = false
        # Outside the overview the bundled plugin keeps the dock hidden.
        test "$(noctalia_msg config-get dock.enabled)" = false
    """)
    vm.screenshot("niri.png")
    windows = NIRI_ENV + "\nniri_msg windows"
    foot = r'''"app_id" *: *"foot"'''
    vm.key("meta_l", "t")
    vm.ready("niri: the stock shortcut opened a real foot window", windows + f" | grep -E '{foot}'", 25)
    vm.key("meta_l", "q")
    vm.ready("niri: the stock shortcut closed foot", NIRI_ENV + f"""
        windows=$(niri_msg windows)
        ! grep -E '{foot}' <<< "$windows"
    """, 25)
    overview_search = NIRI_ENV + """
        niri_msg overview-state | grep -Eq '"is_open"[[:space:]]*:[[:space:]]*true'
        noctalia_msg status | grep -F '"adamite/overview-search:results"'
        test "$(noctalia_msg config-get dock.enabled)" = true
    """
    overview_closed = NIRI_ENV + """
        niri_msg overview-state | grep -Eq '"is_open"[[:space:]]*:[[:space:]]*false'
        noctalia_msg status | grep -Eq '"panelOpen"[[:space:]]*:[[:space:]]*false'
        test "$(noctalia_msg config-get dock.enabled)" = false
    """
    vm.key("meta_l", "o")
    vm.ready("niri: opening overview focuses the bundled search", overview_search, 25)
    vm.key("esc")
    vm.ready("niri: Escape closed the overview and search", overview_closed, 25)
    vm.key("meta_l", "o")
    vm.ready("niri: overview search is ready on reopen", overview_search, 25)
    for key in "foot":
        vm.key(key)
    vm.key("ret")
    vm.ready("niri: typing without a click launched foot from overview search", windows + f" | grep -E '{foot}'", 25)
    vm.ready("niri: launching from search closed the overview", overview_closed, 25)
    vm.ready("niri: the app from overview search runs in its own scope, not Noctalia's", USER_ENV + """
        pid=$(pgrep -u "$uid" -n -x footclient)
        cgroup=$(cat "/proc/$pid/cgroup")
        grep -F '/app.slice/' <<< "$cgroup"
        ! grep -F 'noctalia.service' <<< "$cgroup"
    """, 25)
    vm.key("meta_l", "q")
    vm.ready("niri: closed foot after testing overview search", NIRI_ENV + f"""
        windows=$(niri_msg windows)
        ! grep -E '{foot}' <<< "$windows"
    """, 25)
    vm.ready("niri: the controller service is running", USER_ENV + """
        as_user systemctl --user is-active --quiet adamite-niri-gamepad.service
        grep -F 'Adamite controller mouse' /proc/bus/input/devices
    """, 25)
    vm.check("niri: a virtual controller pressed L3", CONTROLLER_L3, 30)
    vm.ready("niri: L3 on a controller opened the overview and its search", overview_search, 25)
    vm.check("niri: a virtual controller pressed L3 again", CONTROLLER_L3, 30)
    vm.ready("niri: L3 on a controller closed the overview", overview_closed, 25)
    wallet_open(vm, "niri")
    # GNOME's portal shares through niri itself; it brings oo7, which must stay off.
    vm.ready("niri: the live ScreenCast portal advertises monitor and window capture", USER_ENV + """
        types=$(as_user busctl --user --timeout=8s get-property org.freedesktop.portal.Desktop \\
            /org/freedesktop/portal/desktop org.freedesktop.portal.ScreenCast AvailableSourceTypes)
        test "${types%% *}" = u
        test $(( ${types#* } & 3 )) -eq 3
        ! as_user systemctl --user is-active --quiet oo7-daemon.service
    """, 35)
    vm.key("meta_l", "alt", "l")
    locked = f"loginctl show-session {shlex.quote(niri)} -p LockedHint --value"
    vm.ready("Noctalia locked niri through the shipped shortcut", f'test "$({locked})" = yes', 25)
    time.sleep(2)  # Let Noctalia finish presenting the lock surface before typing.
    vm.password(password)
    vm.ready("Noctalia unlocked niri with the account password", f'test "$({locked})" = no', 25)
    brave(vm, "niri")
    vm.ready("niri: Brave appeared as a native Wayland window", windows + " | grep -Ei '\"app_id\" *: *\"[^\"]*brave'", 25)


def main(work, artifacts):
    # Copy only OVMF's small writable variable store. QEMU opens the installed
    # raw disk directly; there is no second disk copy or host storage passthrough.
    firmware = Path("/usr/share/OVMF")
    variables = work / "OVMF_VARS.fd"
    variables.write_bytes((firmware / "OVMF_VARS_4M.fd").read_bytes())
    with (artifacts / "qemu.log").open("w") as log:
        xvfb, display = start_xvfb(log)
        try:
            run_vm(work, artifacts, firmware, variables, log, display)
        finally:
            stop(xvfb)


def start_xvfb(log):
    # niri refuses software rendering, so the guest gets a virgl GPU. QEMU draws
    # it with the host's Mesa in this private X screen, which screenshots grab.
    read, write = os.pipe()
    xvfb = subprocess.Popen(
        ["Xvfb", "-displayfd", str(write), "-screen", "0", f"{WIDTH}x{HEIGHT}x24", "-nolisten", "tcp"],
        pass_fds=(write,), stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
    )
    os.close(write)
    with os.fdopen(read) as reply:
        number = reply.readline().strip()
    if not number.isdigit():
        stop(xvfb)
        raise RuntimeError("Xvfb did not start; see qemu.log")
    return xvfb, f":{number}"


def stop(process):
    process.terminate()
    try:
        process.wait(timeout=10)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=5)


def run_vm(work, artifacts, firmware, variables, log, display):
    vm = subprocess.Popen(
        ["qemu-system-x86_64", "-machine", "q35,accel=kvm", "-cpu", "host", "-smp", "3", "-m", "5120",
         "-drive", f"if=pflash,format=raw,readonly=on,file={firmware / 'OVMF_CODE_4M.fd'}",
         "-drive", f"if=pflash,format=raw,file={variables}",
         "-drive", f"if=virtio,format=raw,file={work / 'candidate.raw'}",
         "-vga", "none", "-device", f"virtio-vga-gl,xres={WIDTH},yres={HEIGHT}",
         # Not -full-screen: with no window manager, SDL never resizes that window,
         # so the guest is told its monitor is the 640x480 startup size.
         "-display", "sdl,gl=on,window-close=off",
         "-nic", "none", "-monitor", "none", "-no-reboot",
         "-serial", f"file:{artifacts / 'serial.log'}", "-serial", f"unix:{work / 'guest.sock'},server=on,wait=off",
         "-qmp", f"unix:{work / 'qmp.sock'},server=on,wait=off"],
        stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT, env={**os.environ, "DISPLAY": display},
    )
    try:
        # SDL centers the startup window, which would then grow off the screen's
        # edge. Pin it to the corner so it always covers what screenshots grab.
        # Two calls: a chained command would be read as search's name pattern.
        xdotool = {"stdin": subprocess.DEVNULL, "stderr": log, "env": {**os.environ, "DISPLAY": display},
                   "timeout": 30, "check": True}
        try:
            windows = subprocess.run(["xdotool", "search", "--sync", "--pid", str(vm.pid)],
                                     stdout=subprocess.PIPE, text=True, **xdotool).stdout.split()
            for window in windows:
                subprocess.run(["xdotool", "windowmove", "--sync", window, "0", "0"], stdout=log, **xdotool)
        except subprocess.SubprocessError as error:
            raise RuntimeError(f"Could not place the VM window: {error}") from error
        with connect(work / "qmp.sock", vm) as qmp, connect(work / "guest.sock", vm) as serial:
            machine = Machine(qmp, serial, artifacts, display)
            try:
                desktops(machine)
            except Exception:
                try:
                    machine.screenshot("failed.png")
                except (OSError, RuntimeError, ValueError) as error:
                    print(f"Could not capture failure framebuffer: {error}", file=sys.stderr)
                raise
            finally:
                try:
                    _, journal = machine.run("journalctl -b --no-pager -n 1400 -o short-monotonic", 8)
                    (artifacts / "guest-journal.log").write_text(journal + "\n")
                except (OSError, RuntimeError, ValueError) as error:
                    print(f"Could not collect guest journal: {error}", file=sys.stderr)
                try:
                    _, wallet = machine.run(WALLET_STATE, 12)
                    (artifacts / "guest-wallet.log").write_text(wallet + "\n")
                except (OSError, RuntimeError, ValueError) as error:
                    print(f"Could not collect wallet state: {error}", file=sys.stderr)
                machine.close()
    finally:
        stop(vm)


def interrupted(signum, _frame):
    raise RuntimeError(f"VM validation interrupted by signal {signum}")


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupted)
    try:
        main(*(Path(arg).resolve() for arg in sys.argv[1:]))
    except (OSError, RuntimeError, ValueError) as error:
        sys.exit(f"Candidate VM validation failed: {error}")
