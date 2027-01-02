#!/usr/bin/env python3
"""Unlock an encrypted disk with the candidate's initramfs, then boot the installed candidate and
drive the real greeter and locks via QMP."""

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

from PIL import Image, ImageGrab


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
        # GRUB reads the serial lines too, and a probe typed at its menu stops the
        # boot ('e' opens its editor). The kernel is quiet, so stay silent until the
        # login prompt on ttyS0 shows Linux is up; if it never shows, probe anyway.
        log = self.artifacts / "serial.log"
        try:
            wait_for("the serial login prompt", 150,
                     lambda: (log.exists() and b" login: " in log.read_bytes(), "not shown yet"))
        except RuntimeError as error:
            print(f"{error}; probing anyway", flush=True)

        def probe():
            try:
                status, output = self.run("systemctl is-active --quiet systemd-logind.service", 2)
                return status == 0, output
            except TimeoutError:
                return False, "no reply on the guest-only debug serial console"

        wait_for("booted guest and logind", 180, probe)


# Execute against the actual user's already-running Wayland session. setpriv
# avoids opening a second PAM/logind session.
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


# Plugs in a virtual controller as root, presses one button, then unplugs it. udev gives the
# logged-in session access to it, as it would to a real controller.
CONTROLLER = """
/usr/bin/python3 - <<'PY'
import time
from evdev import AbsInfo, UInput, ecodes as e
axis = AbsInfo(0, -32768, 32767, 16, 128, 0)
pad = UInput({e.EV_KEY: [e.BTN_SOUTH, e.BTN_EAST, e.BTN_THUMBL, e.BTN_THUMBR],
              e.EV_ABS: [(e.ABS_X, axis), (e.ABS_Y, axis)]}, name="Adamite check controller")
time.sleep(3)  # udev's ACL, then the service opening it
for value in (1, 0):
    pad.write(e.EV_KEY, e.%s, value)
    pad.syn()
time.sleep(1)
pad.close()
print("pressed %s")
PY
"""


def press(button):
    return CONTROLLER.replace("%s", button)


# Read-only snapshot for the artifacts; listing wallets never opens one.
WALLET_STATE = USER_ENV + """
ls -la "$home/.local/share/kwalletd" 2>&1 || true
cat "$home/.config/kwalletrc" 2>&1 || true
as_user busctl --user --timeout=3s list --no-pager 2>&1 | grep -i -E 'wallet|secret' || true
as_user busctl --user --timeout=5s call org.kde.kwalletd6 /modules/kwalletd6 org.kde.KWallet wallets 2>&1 || true
"""


def desktop_session(vm, seconds=90):
    return vm.ready("Active password-authenticated Wayland desktop on seat0", f"""
        session=$(loginctl show-seat seat0 -p ActiveSession --value)
        test -n "$session"
        test "$(loginctl show-session "$session" -p Name --value)" = {USER}
        test "$(loginctl show-session "$session" -p Service --value)" = adamite-greeter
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
            return desktop_session(vm, 30 if attempt < attempts else 90)
        except RuntimeError:
            if attempt == attempts:
                raise
            print(f"Login attempt {attempt} started no session; typing the password again", flush=True)


def greeter(vm, service):
    vm.ready(f"{service} greeter on the VM display", f"""
        systemctl is-active --quiet greetd.service
        session=$(loginctl show-seat seat0 -p ActiveSession --value)
        test -n "$session"
        test "$(loginctl show-session "$session" -p Name --value)" = {service}
        test "$(loginctl show-session "$session" -p Class --value)" = greeter
    """)
    # The greeter's session exists before the QML view accepts input.
    time.sleep(3)


def brave(vm, desktop):
    vm.check(f"{desktop}: starting installed Brave Origin on Wayland", USER_ENV + """
        test -x /opt/brave.com/brave-origin/brave-origin
        as_user systemd-run --user --quiet --collect --unit=adamite-candidate-brave \\
            /usr/bin/brave-origin --ozone-platform=wayland --no-first-run --no-default-browser-check about:blank
    """)
    vm.ready(f"{desktop}: the running Brave executable uses the GNOME keyring from its launcher", USER_ENV + """
        # The package launcher may wrap rather than exec the browser. Inspect
        # the real browser process in the transient service, not the shell.
        group=$(as_user systemctl --user show adamite-candidate-brave -p ControlGroup --value)
        test -n "$group"
        for pid in $(cat "/sys/fs/cgroup$group/cgroup.procs"); do
            if [[ $(readlink "/proc/$pid/exe") == /opt/brave.com/brave-origin/brave ]] &&
                tr '\\0' '\\n' < "/proc/$pid/cmdline" | grep -Fx -- --password-store=gnome-libsecret; then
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
    service = "greetd"
    vm.check("Candidate login is the greetd greeter", "systemctl is-enabled --quiet greetd.service")
    password = secrets.token_hex(8)
    # Test-only user, on the installed disk only. The greeter starts once
    # graphical.target does, so the user and the niri preselection must exist first.
    vm.check("Creating the disposable guest account and preselecting niri", f"""
        ! systemctl is-active --quiet greetd.service
        useradd --create-home --comment Adamite {USER}
        printf '%s:%s\\n' {USER} {password} | chpasswd
        greeter_home=$(getent passwd greetd | cut -d: -f6)
        state="$greeter_home/.local/share/adamite-greeter/state.json"
        install -d -o greetd -g greetd "${{state%/*}}"
        printf '{{"last_user": "%s", "sessions": {{"%s": "niri"}}}}\\n' {USER} {USER} > "$state"
        chown greetd: "$state"
        test -r /usr/share/wayland-sessions/niri.desktop
        systemctl start --no-block graphical.target
    """, 25)
    nix(vm)
    niri = login(vm, service, password)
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
    time.sleep(1)
    image = vm.screenshot("niri.png")
    # A drawn desktop has a wallpaper; a blank or text screen has few colours.
    if image.getcolors(256) is not None:
        raise RuntimeError("The niri screenshot is nearly blank; the VM's 3D display may not be drawing")
    print(f"Captured the niri desktop ({image.width}x{image.height})", flush=True)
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
        as_user systemctl --user is-active --quiet adamite-gamepad.service
        grep -F 'Adamite controller mouse' /proc/bus/input/devices
    """, 25)
    vm.check("niri: a virtual controller pressed L3", press("BTN_THUMBL"), 30)
    vm.ready("niri: L3 on a controller opened the overview and its search", overview_search, 25)
    vm.check("niri: a virtual controller pressed L3 again", press("BTN_THUMBL"), 30)
    vm.ready("niri: L3 on a controller closed the overview", overview_closed, 25)
    vm.check("niri: a virtual controller pressed R3", press("BTN_THUMBR"), 30)
    vm.ready("niri: R3 on a controller opened the touch keyboard", NIRI_ENV + "\nniri_msg layers | grep -F adamite-keyboard", 25)
    vm.check("niri: a virtual controller pressed B", press("BTN_EAST"), 30)
    vm.ready("niri: B on a controller closed the touch keyboard", NIRI_ENV + """
        layers=$(niri_msg layers)
        ! grep -F adamite-keyboard <<< "$layers"
    """, 25)
    # GNOME's portal shares through niri itself. oo7 is the secret store, unlocked at login.
    vm.ready("niri: the live ScreenCast portal advertises monitor and window capture", USER_ENV + """
        types=$(as_user busctl --user --timeout=8s get-property org.freedesktop.portal.Desktop \\
            /org/freedesktop/portal/desktop org.freedesktop.portal.ScreenCast AvailableSourceTypes)
        test "${types%% *}" = u
        test $(( ${types#* } & 3 )) -eq 3
        as_user systemctl --user is-active --quiet oo7-daemon.service
    """, 35)
    vm.ready("niri: the lock screen is ready to lock before sleep", USER_ENV + """
        as_user systemctl --user is-active --quiet adamite-lock-watch.service
    """, 25)
    vm.key("meta_l", "alt", "l")
    locked = f"loginctl show-session {shlex.quote(niri)} -p LockedHint --value"
    vm.ready("Adamite's lock screen locked niri through the shipped shortcut", f'test "$({locked})" = yes', 25)
    time.sleep(2)  # Let the lock screen finish appearing before typing.
    vm.password(password)
    vm.ready("Adamite's lock screen unlocked niri with the account password", f'test "$({locked})" = no', 25)
    brave(vm, "niri")
    vm.ready("niri: Brave appeared as a native Wayland window", windows + " | grep -Ei '\"app_id\" *: *\"[^\"]*brave'", 25)


def unlock(work, artifacts, firmware):
    """Type the recovery key of an encrypted disk into adamite-unlock, as when the TPM can't unlock it."""
    disk, serial, screen = work / "unlock", artifacts / "unlock-serial.log", work / "unlock/screen.ppm"
    uuid = (disk / "uuid").read_text().strip()
    with (artifacts / "qemu.log").open("a") as log:
        process = subprocess.Popen(
            ["qemu-system-x86_64", "-machine", "q35,accel=kvm", "-cpu", "host", "-smp", "2", "-m", "2048",
             "-drive", f"if=pflash,format=raw,readonly=on,file={firmware / 'OVMF_CODE_4M.fd'}",
             "-drive", f"if=pflash,format=raw,snapshot=on,file={firmware / 'OVMF_VARS_4M.fd'}",
             "-drive", f"if=virtio,format=raw,file={disk / 'disk.raw'}",
             "-kernel", str(disk / "vmlinuz"), "-initrd", str(disk / "initramfs.img"),
             "-append", f"console=tty0 console=ttyS0 rd.luks.uuid={uuid} root=/dev/mapper/luks-{uuid} rw",
             "-vga", "std", "-display", "none", "-nic", "none", "-monitor", "none", "-no-reboot",
             "-serial", f"file:{serial}", "-qmp", f"unix:{disk / 'qmp.sock'},server=on,wait=off"],
            stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
        )
    try:
        with connect(disk / "qmp.sock", process) as qmp:
            vm = Machine(qmp, None, artifacts, None)

            def drawn():
                vm.monitor("screendump", filename=str(screen))
                with Image.open(screen) as image:
                    image.save(artifacts / "unlock.png")
                    # Nothing else at startup has this color: the password field's edge, and the enter key if shown.
                    colors = image.convert("RGB").getcolors(1 << 24)
                count = sum(n for n, color in colors if color == (0x40, 0xE0, 0xD0))
                return count > 1000, "see unlock.png and unlock-serial.log"

            wait_for("adamite-unlock on the screen", 120, drawn)
            print("adamite-unlock asked for the encrypted disk's key", flush=True)
            # Without its dashes, which only adamite-unlock adds: systemd's text prompt would refuse it.
            for letter in (disk / "key").read_text().replace("-", ""):
                vm.key(letter)
            vm.key("ret")
            wait_for("the system on the encrypted disk", 60,
                     lambda: (b"UNLOCKED-AND-STARTED" in serial.read_bytes(), "see unlock-serial.log"))
            print("The recovery key unlocked the disk, and the system on it started", flush=True)
            vm.close()
    finally:
        stop(process)


def main(work, artifacts):
    # Copy only OVMF's small writable variable store. QEMU opens the installed
    # raw disk directly; there is no second disk copy or host storage passthrough.
    firmware = Path("/usr/share/OVMF")
    variables = work / "OVMF_VARS.fd"
    variables.write_bytes((firmware / "OVMF_VARS_4M.fd").read_bytes())
    (artifacts / "qemu.log").write_text("")
    unlock(work, artifacts, firmware)
    with (artifacts / "qemu.log").open("a") as log:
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
