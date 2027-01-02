# Testing Adamite

Adamite is tested at three levels:

| Level | Where | Run by | Publishes? |
|---|---|---|---|
| [Local build](#local-build) | your machine | you | no |
| [CI pipeline](#ci-pipeline) | GitHub Actions, in a VM with no network | the daily schedule or a dispatch | yes, if every check passes |
| [Manual checks on a booted system](#manual-checks-on-a-booted-system) | your installed Adamite | you, as root | no |

CI catches most regressions before anything reaches `latest`. The manual checks cover what CI can't: the network, root-only operations, and real hardware.

## Local build

To check that the image still builds, without deploying it:

```bash
podman build --pull=always -f Containerfile -t localhost/adamite-test .
```

Don't use `update.sh` to test a change: it runs `bootc switch` and changes the running system.

To run CI's full validation, including the VM boot, against that local image you need x86_64, access to `/dev/kvm`, and `podman`, `qemu-system-x86_64`, `python3`, `losetup`, `Xvfb` and `xdotool`:

```bash
sudo bash .github/scripts/validate-candidate.sh localhost/adamite-test ./candidate-out
```

It writes the same screenshots and logs as CI to `./candidate-out` (see [Reading a failure](#reading-a-failure)).

## CI pipeline

[`build.yml`](../.github/workflows/build.yml) runs daily and on dispatch from **Actions → Build Custom Image**. A passing run signs and publishes `ghcr.io/<owner>/adamite:latest`, so **starting a build is a release**, not just a test. A failure at any step leaves `latest` alone.

| Step | Script | What it checks |
|---|---|---|
| Check release inputs | [`release-inputs.sh`](../.github/scripts/release-inputs.sh) | Skips the run unless the Anatase base, the commit or the versions of Adamite's added RPMs changed. |
| Check the signing key | [`publish-candidate.sh --check-key`](../.github/scripts/publish-candidate.sh) | The passphrase decrypts the key, and the key matches the published public key. |
| Build candidate | `Containerfile` | The image builds. |
| Split candidate | chunkah, from Fedora | Splits the image into up to 128 layers by package, so updates download only what changed. Every check after this runs on the split image. |
| Validate, inside the image | [`check-candidate-image.sh`](../.github/scripts/check-candidate-image.sh) | `bootc container lint`; Hyprland, niri and labwc configs; the controller service is enabled and starts, and the touch keyboard is installed; the initramfs has the disk password prompt, with systemd's text prompt as its fallback; `hyprpm --help`, with no compiler or plugin SDK in the image; Nix units, directories and SELinux labels; the Nix GPU command's syntax, its enabled timer and the NVIDIA Vulkan driver path; the Agent Nap USB service and `swayidle`; Gaming Mode's session and scripts, the Steam setup screen's self-test and libraries, SteamOS Manager with the ROG Ally profile, vpower, Handheld Daemon enabled with its TDP controls off, switcheroo-control enabled and starting commands without its service, and the backlight udev rule; distrobox installed and toolbox removed; the `adamite` command and its settings window, its Install Bazaar launcher entry and the Flathub remote; the ISO's live setup, run in the throwaway container (liveuser, sudoers, greetd autologin, niri config, the installer's entries), and the offline install helper's syntax. |
| Validate, in a booted VM | [`validate-candidate.sh`](../.github/scripts/validate-candidate.sh) and [`check-candidate-desktop.py`](../.github/scripts/check-candidate-desktop.py) | Installs the image to a disk with `bootc install` and boots it in QEMU with no network card, then checks: password login through the greetd greeter into niri, lock/unlock, Noctalia, Brave, the screen-capture portals, a virtual controller opening and closing niri's overview with L3 and the touch keyboard with R3 and B (and the service's virtual mouse existing), and Nix (mount, daemon, sandboxed builds, a system service running a store program, no SELinux denials). |
| Validate, unlocking a disk | The same two scripts, before the desktop | The image's own kernel and initramfs start with a small encrypted disk. `adamite-unlock` appears, takes a recovery key typed on a keyboard without its dashes, and the system on the disk starts. It doesn't cover the TPM, touch or controllers, or an encrypted install of the whole image. |
| Check RPMs did not change | `image-packages.sh fingerprint` | Repos didn't publish new RPM versions mid-build. If they did, rerun. |
| Upload diagnostics | | Uploads the `candidate-vm` artifact, even when a step fails. |
| Sign, verify and promote | [`publish-candidate.sh`](../.github/scripts/publish-candidate.sh) | Signs the exact tested image, verifies the signature and tags it `latest`. |

CI doesn't check saved-login reuse across sessions, real screen-capture frames, anything that needs the network, or GPU acceleration. The [manual checks](#manual-checks-on-a-booted-system) cover those.

### Reading a failure

The run log names the failing check: `Candidate VM validation failed: <check> (guest exit N): <output>`. For more, download the artifact:

```bash
gh run download <run-id> -D ./run-<run-id>
```

| File in `candidate-vm/` | Use it for |
|---|---|
| `desktop-checks.log` | Every check in order, with its output. The last line is the failure. |
| `image-checks.log` | Output of `check-candidate-image.sh`. |
| `guest-journal.log` | The guest's journal: unit failures, SELinux denials (`avc: denied`). It may end shortly before the failing check. |
| `unlock.png`, `unlock-serial.log` | The disk password prompt's last screen before typing, and that VM's boot console. |
| `failed.png`, `niri.png` | What the VM's screen showed. |
| `serial.log`, `qemu.log`, `install.log` | Boot console, QEMU and `bootc install` output. |

**Flakes:** the desktop checks wait on real sessions, so a timeout occasionally fails a run that a rerun passes. This happened once to niri's Brave/KWallet check. Rerun only the failed job (`gh run rerun <run-id> --failed`), and only if the failing check has nothing to do with the change. If it fails a second time, treat it as a real failure.

### Writing VM checks

Checks live in `check-candidate-desktop.py`. `vm.check(description, script, seconds)` must pass; `vm.ready(...)` retries until it passes or times out.

- **How a script runs:** as root, through `bash -e -o pipefail`, in systemd's debug shell on the guest's second serial port. Keep each script under the serial line limit (about 3 KB once base64-encoded).
- **A normal user:** prefix the script with `USER_ENV` and run commands through `as_user`. Use `systemd-run --user` for things that need the session.
- **No network:** the VM has no network card, so test Nix with `nix-store --add` and plain `derivation`s, not nixpkgs.
- **No `systemd-run --pipe`** for system units: systemd can't take over the debug shell's serial tty and drops the connection. Report a result through the exit status instead.
- **Stdout is the check's output:** it's printed on success and shown on failure, so print what someone debugging the failure needs to see.

## Manual checks on a booted system

### Release checklist

Before relying on a release, test **Plasma and one Noctalia session** in a disposable VM. The steps are in [Checking a release](../readme.md#checking-a-release) in the readme: password login and lock, saved Brave logins across sessions, and WebRTC screen sharing.

### Agent Nap

CI only checks that `adamite-nap-usb.service` and its polkit rule are there, since the VM has no lock screen to nap behind and no USB keyboard. By hand, on battery with a USB keyboard or mouse plugged in:

1. Run `adamite nap`. The screen locks, and the monitors turn off about 10 seconds later.
2. Over SSH, `systemctl is-active adamite-nap-usb` says `active`, and `systemd-inhibit --list` shows Adamite blocking sleep.
3. Close and open the lid, then press a key on the built-in keyboard. The monitors turn on and nothing was suspended.
4. Unlock. Within 5 seconds the service is inactive and the block is gone.

### Nix as root

[`test-nix-root.sh`](../.github/scripts/test-nix-root.sh) covers the Nix checks that need root and the network. Run it from your normal account on a booted Adamite:

```bash
sudo bash .github/scripts/test-nix-root.sh                    # about 60 checks
sudo bash .github/scripts/test-nix-root.sh --with-temp-user   # adds a throwaway second user
```

It takes about a minute and exits non-zero if anything fails. Results:

- **PASS** means the check held.
- **FAIL** means a real problem.
- **WARN** means something worth knowing that isn't an image defect.
- **INFO** is for context.
- **SKIP** means the check needs the network and there was none.

The full output goes to `/var/tmp/nix-root-test-<date>.log`.

It covers 8 areas:

1. **Image and units:** packages, the SELinux module, how the units are wired together, and tmpfiles.
2. **Mount and disk:** the bind mount, the read-only image `/nix`, and permissions.
3. **Build users.**
4. **Trust:** only root is trusted, and users can't turn off the sandbox or add substituters.
5. **Sandboxed builds:** as your user, as root and through the daemon.
6. **Daemon lifecycle:** including a restart during a build.
7. **System and user services** running Nix programs, plus SELinux denials.
8. **A simulated SELinux relabel.**

**What it changes, all undone before it exits, even on Ctrl+C:** it restarts the Nix daemon, briefly changes SELinux labels, runs short transient units, and with the option creates and deletes a user. It never touches your profiles and never garbage-collects. Its small test builds stay in the store until your next `nix store gc`.

If an earlier run left failed transient units behind, clear them with `sudo systemctl reset-failed`. If the store was created before the store labeling was added, relabel it once with `sudo restorecon -R /var/lib/nix`.

### Things worth knowing when testing Nix

- **The build sandbox's `/bin/sh` is busybox without applets:** a plain `derivation` has shell builtins only, so there's no `cat`, `sleep` or `mkdir`. Use `read` loops, or reference a store path such as coreutils.
- **`nix store info` prints to stderr.**
- **systemd logs a command it's starting as `comm="(name)"`**, so filters for SELinux denials need to allow the parentheses.
- **GPU apps from Nix need their own drivers.** `adamite-nix-gpu.timer` sets them up after boot, once something is installed with Nix; `journalctl -b -u adamite-nix-gpu` shows what it did. CI only checks its syntax, its units, the NVIDIA Vulkan path and that the NVIDIA files it copies exist, because the VM has no network or GPU. By hand, run it, then `nix shell nixpkgs#mesa-demos nixpkgs#vulkan-tools -c sh -c 'eglinfo -B; vulkaninfo --summary'`, which should name your GPU. NVIDIA is listed twice in Vulkan, once per driver file.
