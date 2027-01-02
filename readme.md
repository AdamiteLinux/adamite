<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./res/branding/adamite-wordmark-dark.svg">
  <img alt="Adamite" src="./res/branding/adamite-wordmark.svg" width="480">
</picture>

# Adamite

Adamite is a bootable image built on Fedora's own [fedora-bootc](https://docs.fedoraproject.org/en-US/bootc/), made for handhelds and controllers. It has no KDE. At Adamite's touch-friendly login screen you pick **niri, Hyprland or labwc**, each with the [Noctalia](https://noctalia.dev/) shell and Adamite's turquoise theme. The kernel is the Open Gaming Collective kernel with NVIDIA's open modules, from [Universal Blue](https://github.com/ublue-os/akmods).

> **Adamite is no longer based on Anatase.** If you run the old Anatase-based Adamite, its next update replaces it with this image: Plasma, KWallet and Anatase's handheld tools go away. To keep them, run `sudo bootc switch i.anatase.org/anatase:stable` before updating.

See [desktop sessions](#noctalia-hyprland-niri-sway-and-labwc), [game controllers and the touch keyboard](#game-controllers-and-the-touch-keyboard) and [included apps](#extra-apps). Some sections below still describe the Anatase-based image and are being rewritten.

## Installing

Adamite installs onto a whole disk and erases it. Download the [latest ISO](https://iso.adamite.org/adamite.iso) ([torrent](https://iso.adamite.org/adamite.torrent), [SHA-256](https://iso.adamite.org/adamite.iso.sha256)), write it to a USB stick, and boot it. It starts a live niri session with the controller controls, and Adamite's installer opens in it.

By default the installer downloads the newest Adamite from GitHub (`ghcr.io/adamitelinux/adamite:latest`), so the device needs the internet while it installs. On the last page you can tick **Install from this USB stick** instead, which works offline: it copies the live system you're running, which is the Adamite image the ISO was built from. That way is experimental and needs about 4 GB of free memory, and the first update afterwards downloads the whole image once. The installer can erase a whole disk, or install next to Windows or another Linux, such as Ubuntu, Arch, Fedora, Bazzite, openSUSE or NixOS, by making it smaller with a slider: back up first. For Windows, turn off BitLocker and shut it down fully (hold Shift while choosing Shut down). A system on an encrypted partition, like Anatase, shows up once you unlock it with its passphrase. A menu then lets you pick the other system or Adamite when the device starts. Next to Fedora, Bazzite or Anatase, Adamite gets an EFI partition of its own.

On devices with a TPM 2.0 chip, the installer encrypts Adamite by default (untick **Encrypt Adamite** on the last page to skip it). The TPM unlocks the disk when the device starts, and the last page shows a recovery key: write it down. Adamite asks for it when the TPM can't unlock the disk, for example after a firmware update or a Secure Boot change. You can type it with the touch keyboard on the screen, a game controller or a keyboard, with or without its dashes. Esc switches to a plain text prompt.

The kernel is signed with Universal Blue's key, which PCs don't trust by default. With Secure Boot on, the USB stick opens a blue key screen (MokManager) the first time: choose **Enroll key from disk**, open `ADAMITE`, pick `ublue.der`, confirm, reboot, and boot the stick again. You need a keyboard for this, or you can turn Secure Boot off instead.

### Updating

```bash
sudo bootc upgrade
```

The image is split into layers by package, so an update downloads only the packages that changed. The first update after this split came in downloads the whole image once.

If you installed before Adamite was published to GHCR, point the system at it once: `sudo bootc switch ghcr.io/adamitelinux/adamite:latest`. To require an Adamite signature on updates, follow [Verified installation](#verified-installation). `i.adamite.org/adamite` is a read-only front for the same image; use GHCR for verified installation.

### Go back

To boot the previous deployment, run `sudo bootc rollback` and restart.

### Verified installation

The [image signing release](https://github.com/AdamiteLinux/adamite/releases/tag/image-signing-key) publishes the public key. Download it from the official Adamite GitHub project, not from the registry you're verifying, and install it as `/etc/containers/adamite-image.pub`:

```bash
curl -fLO https://github.com/AdamiteLinux/adamite/releases/download/image-signing-key/adamite-image.pub
sudo install -m 0644 adamite-image.pub /etc/containers/adamite-image.pub
```

In `/etc/containers/registries.d/adamite.yaml`, enable signature discovery for GHCR's Adamite repository. If there's already an entry for this exact repository, edit it rather than adding a duplicate:

```yaml
docker:
  ghcr.io/adamitelinux/adamite:
    use-sigstore-attachments: true
```

Back up `/etc/containers/policy.json`. Add this entry under `transports.docker` in that file, retaining the existing rules for other images. If an existing `ghcr.io/adamitelinux/adamite:latest` rule overrides it, replace that rule with the same requirement:

```json
"ghcr.io/adamitelinux/adamite": [
  {
    "type": "sigstoreSigned",
    "keyPath": "/etc/containers/adamite-image.pub",
    "signedIdentity": {
      "type": "exactReference",
      "dockerReference": "ghcr.io/adamitelinux/adamite:latest"
    }
  }
]
```

If root has its own `~/.config/containers/policy.json` or `registries.d`, apply the settings there too: those paths can override the system paths. For `--enforce-container-sigpolicy`, bootc also requires a nonpermissive top-level `default`. If yours is `[{"type":"insecureAcceptAnything"}]`, set it to `[{"type":"reject"}]` and add trust rules for any other images you use before changing it. This affects other container pulls on the host, not just Adamite.

```bash
sudo bootc switch --enforce-container-sigpolicy ghcr.io/adamitelinux/adamite:latest
```

Restart. This deployment records the signature policy for future pulls; rerun the signed switch if you were already tracking the same image without it. If verification fails, check the key, repository and effective policy rather than bypassing it. To switch to another image under a restrictive policy, make sure that image has a matching trust rule first.

## Using the template
To customize Adamite, clone this repository:
```bash
git clone https://github.com/AdamiteLinux/adamite.git
cd adamite
```

To start from stock Anatase instead, use the [upstream template](https://github.com/anatase-org/template).

Customize `Containerfile` to your liking. On an Anatase host, `./update.sh` builds and switches to your local image. It changes the host deployment; do not run it in a Space. To build without deploying, run `podman build --pull=always -f Containerfile -t localhost/adamite-test .`.

### Publishing a fork

The [build workflow](./.github/workflows/build.yml) checks once a day and can also be dispatched from **Actions → Build Custom Image** on the default branch. If you fork the project, enable Actions and the scheduled workflow in your fork. It builds when the Anatase base, Adamite commit, or available versions of Adamite's directly added RPMs change. It checks compositor configuration and boots the candidate in a VM before publishing; a failed check leaves `latest` alone.

Set up signing before the first run. Create a key pair once, outside the repository, and store the private key and passphrase in repository secrets:

```bash
umask 077; mkdir -p ~/adamite-signing && cd ~/adamite-signing
skopeo generate-sigstore-key --output-prefix adamite
gh secret set SIGNING_KEY -R <your-username>/adamite < adamite.private
gh secret set SIGNING_PASSPHRASE -R <your-username>/adamite
```

Keep an offline backup and never commit the private key. Each build checks that the passphrase decrypts the key before it starts, so a wrong secret fails in seconds. The first successful run publishes the public key as an `image-signing-key` release asset and verifies the candidate before promoting that exact image to `ghcr.io/<your-username>/adamite:latest`. Subsequent runs refuse to publish if the signing key differs from the published public key. Use the fork's public key and image reference when adapting the verified install steps.

### Checking a release

The workflow attaches VM screenshots and diagnostics to the run. It checks password login and lock/unlock in Plasma and niri, Noctalia startup, KWallet availability, Brave startup, Nix store writes and sandboxed builds through the daemon (offline, without SELinux denials), and whether the Plasma and niri portals advertise screen capture. [TESTING.md](./documentation/TESTING.md) explains each check, how to read a failure, and the manual Nix test. CI does not check saved-login reuse or actual video frames. For those, test **Plasma and one Noctalia session** in a disposable VM:

1. Sign in from the login screen with a password. Lock, then unlock with that password.
2. Save a dummy website login in Brave, then sign out and sign into the other session. Confirm Brave can still use the saved login without opening a different KWallet.
3. Start a [WebRTC screen-sharing test](https://webrtc.github.io/samples/src/content/getusermedia/getdisplaymedia/) in each session. Choose a screen in the picker and confirm that live content reaches the page before stopping capture.

> [!NOTE]
> **Remember:** use `FROM i.anatase.org/base:stable` when you want to use a different Desktop Environment. To extend Anatase, use `FROM i.anatase.org/anatase:stable` 

## Examples

In the [`./examples`](./examples/) folder, you will find Containerfiles for inspiration, such as ones for Gnome and Cosmic. Feel free to experiment and then PR new examples as well!

## OS name

Adamite shows up as "Adamite" in System Settings and tools like `fastfetch`. Existing boot entries can still say Anatase. Only `NAME` and `PRETTY_NAME` in `/usr/lib/os-release` change. `ID=anatase` and the other fields stay as they are, so anything that checks for Anatase, including Steam and the updater, still works.

## Logo

Adamite uses its own logo, a faceted bipyramid, instead of Anatase's in the launcher, About System, the Plasma splash, Steam's update screen and `fastfetch`. The logo and wordmark are in [`res/branding/`](./res/branding/) as SVG and PNG, and [`files/branding/`](./files/branding/) holds the copies that go into the image, under Anatase's file names.

`fastfetch` also shows its labels in the logo's turquoise instead of yellow. To change that, copy `/etc/xdg/fastfetch/config.jsonc` to `~/.config/fastfetch/` and edit `display.color`.

The early boot splash can still show Anatase's logo, since the initramfs isn't rebuilt. Anatase's wallpapers, themes and theme previews are unchanged; Adamite's own Plasma themes come on top (see [Colours](#colours)). The wordmark's lettering is outlined from [Cantarell](https://gitlab.gnome.org/GNOME/cantarell-fonts) (OFL).

## Colours

Adamite's accent colour is the logo's turquoise, `#40e0d0`, with the darker `#0c6e66` on light backgrounds:

- **Plasma:** two global themes, Adamite and Adamite Light, with their own colour schemes based on Breeze's. Adamite (dark) is the default, in place of Anatase's gold theme and accent. Both use KDE's Scarlet Tree wallpaper, unless you've set your own, and so do the lock and login screens. Anatase's themes are still there in System Settings. If you never picked a theme yourself, Plasma switches to Adamite at your next login, and back to Anatase's if you return to stock Anatase. New users' panels pin Brave Origin, Dolphin and foot instead of KDE's defaults; existing panels are left alone.
- **Login screen:** the Adamite theme, set in `/etc/xdg/kdeglobals`. Settings you applied to the login screen yourself still win.
- **Hyprland, niri, Sway and labwc:** the same look in Adamite's default configs: 10 px gaps, 2 px turquoise borders around the focused window, dark grey ones around the rest, and, except in Sway, which can't draw them, 12 px rounded corners and soft shadows. Only labwc has title bars.
- **foot:** MesloLGS NF at 11 pt and Adamite's terminal colours, matching Noctalia's palette, in [`/etc/xdg/foot/foot.ini`](./files/foot/foot.ini). Your own `~/.config/foot/foot.ini` replaces it.
- **Noctalia:** a full-width bar, a bottom dock (only in the overview in niri; elsewhere it hides when the workspace has windows), a top-centred launcher with an app grid, and the Scarlet Tree wallpaper with an "Adamite" palette (dark and light). Since those are already chosen, Noctalia's welcome wizard doesn't open on first login. Noctalia has no system-wide config, so these defaults are copied to `~/.config/noctalia` at login if that folder is missing or empty. If you already have one, you can switch to Adamite's with `mv ~/.config/noctalia ~/.config/noctalia.bak && cp -r /usr/share/adamite/noctalia ~/.config/noctalia`. Anything you changed in Noctalia's settings is stored in `~/.local/state/noctalia/settings.toml` and still wins.

If you pick an Adamite theme in Plasma yourself and later switch back to stock Anatase, choose another theme there, since Anatase doesn't have Adamite's.

## Default shell

Adamite keeps Bash as the default instead of automatically switching interactive sessions to zsh. To use Anatase's zsh prompt and aliases, run `zsh` or select it in your terminal profile. Adamite does not change your account's login shell.

## Homebrew (brew-proxy)

Adamite ships [Homebrew](https://brew.sh/) with [brew-proxy](https://codeberg.org/HastD/brew-proxy), set up the same way as [secureblue](https://secureblue.dev). The packages come from secureblue's COPR and are checked against its pinned signing key in [`keys/`](./keys/).

`/home/linuxbrew` belongs to a dedicated `linuxbrew` user. When you run `brew`, the command is passed to a sandboxed daemon that runs as that user, so your own processes can't change brew's binaries:

- Read-only commands (`brew list`, `brew info`, `brew search`) work for everyone.
- `brew update`, `brew upgrade` and `brew cleanup` ask for admin authentication. They don't ask if you're in the `brewadmin` group (`sudo usermod -aG brewadmin $USER`).
- `brew install` and `brew uninstall` always ask for admin authentication. For several changes in a row, use `run0 -u linuxbrew`.

Brew is set up on first boot. `brew-update.timer` and `brew-upgrade.timer` keep it updated automatically.

## Nix

Adamite ships [Nix](https://nixos.org/) from the Fedora repos, in multi-user mode with flakes and the `nix` command enabled. The image's `/nix` is read-only, so `nix.mount` binds `/var/lib/nix` over it, and your store and profiles survive image updates. `nix-daemon` starts the first time you run a `nix` command.

```bash
nix profile add nixpkgs#hello   # install into your profile
nix shell nixpkgs#cowsay        # try something without installing it
nix-collect-garbage -d          # free space in /var/lib/nix
```

The classic commands (`nix-env`, `nix-shell`, `nix-build`) are included too. SELinux stays enforcing. A small module in [`files/nix/`](./files/nix/) labels the store like `/usr/bin`, so system services can run Nix programs, and labels the daemon's socket.

Graphical apps from Nix can't load the GPU drivers in the image directly, so Adamite sets up a driver folder for them at `/run/opengl-driver`: Mesa and Intel's video driver from nixpkgs (about 1.1 GiB, partly shared with your other Nix apps), and the image's own NVIDIA driver if it's loaded, including video decoding, NVENC and CUDA.

`adamite-nix-gpu.timer` does this 30 seconds after boot, once you've installed something with Nix. It downloads Mesa the first time, and after that only adapts the NVIDIA part, offline, when an image update changes that driver. Restart open Nix apps afterwards. It does nothing if you use Home Manager's GPU setup.

To get the drivers without waiting for a reboot, or to update Mesa, run it yourself; it asks for `sudo` to add the link:

```bash
adamite-nix-gpu
```

To turn this off and remove the drivers:

```bash
sudo systemctl disable --now adamite-nix-gpu.timer
sudo rm /etc/tmpfiles.d/adamite-nix-gpu.conf /nix/var/nix/gcroots/adamite-nix-gpu{,-base} /run/opengl-driver
```

## Extra apps

Adamite also ships:

- [foot](https://codeberg.org/dnkl/foot), a lightweight Wayland terminal, from the Fedora repos. The Foot menu entry and Adamite's terminal shortcuts start one shared Foot server on first use per Wayland display, not at login. foot's separate "Foot Client" and "Foot Server" entries are hidden, so menus and search only show Foot. Use `adamite-foot` in your own shortcuts to opt in, or run `foot` for a standalone window. If the shared server crashes, all of its windows close. Plasma's default terminal is still Konsole.
- [Brave Origin](https://brave.com/origin/linux/), from Brave's RPM repo, checked against Brave's release keys in [`keys/`](./keys/). It updates with the image, not through `dnf`. It always uses KWallet, so saved passwords and logins carry over between Plasma and the Noctalia sessions.
- `ffmpeg` and `ffprobe` with H.264 and H.265 encoding (x264, x265), AV1, VP9 and Opus, and VA-API, NVENC and Vulkan hardware acceleration. Fedora's own build leaves out H.264 and H.265, so this one comes from [AdamiteLinux/adamite-pkgs](https://github.com/AdamiteLinux/adamite-pkgs), checked against its key in [`keys/`](./keys/). Its libraries are a private copy that only those two programs use, so Anatase's own ffmpeg libraries are unchanged.
- [Hex](https://anoma.ly/hex/blood/), local voice dictation (hold a shortcut, speak, and it types). This is the Blood rewrite, still in beta. It isn't in Fedora and the vendor ships no signed package, so the image installs a pinned tarball from anoma.ly checked by sha256; it updates with the image when that pin is bumped. Nothing runs until you open Hex. It downloads a speech model on first run and works offline after that.
- Two fonts that aren't in Fedora, downloaded from pinned upstream releases and checked by sha256: [Noto Color Emoji](https://github.com/googlefonts/noto-emoji) in its bitmap version, and [JetBrains Mono Nerd Font](https://www.nerdfonts.com/) (the `JetBrainsMono Nerd Font Mono` family, in regular, bold, italic and bold italic). The bitmap emoji font also works in foot, which can't draw Fedora's vector one. Both share the name "Noto Color Emoji", so a rule in `/etc/fonts/conf.d/50-adamite-bitmap-emoji.conf` hides Fedora's, and every app uses the bitmap one. If you go back to Anatase, you get Fedora's again.
- The `adamite` command, from [AdamiteLinux/adamite-toolkit](https://github.com/AdamiteLinux/adamite-toolkit) through adamite-pkgs. `adamite install bazaar` installs the [Bazaar](https://github.com/kolunmi/Bazaar) app store from Flathub for every user, or updates it. The **Install Bazaar** entry in the app launcher runs it in a terminal, so it works with a controller. `adamite-gui` is a settings window for the same command. Flathub is already set up, but no Flatpak is installed until you ask.
- `adamite nap`, for leaving coding agents such as Claude Code or opencode running while the laptop looks asleep. It locks the screen, turns the monitors off after 10 seconds without input, and blocks sleep, including when you close the lid. Everything keeps running, so agents need no special setup. Unlock the screen to end it, or run `adamite nap stop`. On battery it won't start at 10% or less, and at 10% it ends and suspends for real.
  - It needs a session that runs Noctalia. If the monitors stay on, turn off Noctalia's Caffeine and pause any video.
  - USB keyboards and mice sleep during a nap, because awake ones keep the processor from sleeping deeply: about 8 W instead of 3 W on one laptop with idle agents. If yours doesn't wake the screen, use the built-in keyboard. A small service, `adamite-nap-usb.service`, does this only while napping.
  - The laptop is still on, so don't put it in a bag. It uses much more battery than real sleep, and on the charger the NVIDIA GPU may stay awake.
- `fprintd`, for fingerprint readers that [libfprint supports](https://fprint.freedesktop.org/supported-devices.html). Add a finger with `fprintd-enroll`. The login and lock screens then have a Fingerprint button. Don't turn on `with-fingerprint` in `authselect`: every login would first wait for a finger. Logging in with a finger doesn't unlock the keyring, because that needs your password.
- [NetBird](https://netbird.io/), a WireGuard mesh VPN client, from NetBird's RPM repo, checked against its key in [`keys/`](./keys/). `netbird.service` is enabled, so you only need to run `netbird up` to join your network. Settings such as a self-hosted management URL go in `/etc/sysconfig/netbird`. The GTK tray app (`netbird-ui`) is not included.
- [Distrobox](https://distrobox.it/), from Fedora, in place of Fedora's `toolbox`, which the image removes. It runs other distros' containers with the image's podman, so `distrobox create --image fedora:45 --name dev` gives you a mutable environment where `dnf` works, and its exports show up in the app launcher.

## Noctalia, Hyprland, niri, Sway and labwc

Adamite adds four sessions next to Plasma in the login screen: Hyprland, niri, Sway and labwc, all running the [Noctalia](https://noctalia.dev) shell. Plasma stays the default session.

KDE apps such as Dolphin use Adamite Dark by default in all four login sessions. If you've saved a different KDE colour scheme or set `QT_QPA_PLATFORMTHEME` yourself (for example, to `qt6ct`), your choice still wins.

- Noctalia, niri, xwayland-satellite, Sway, labwc and xdg-desktop-portal-wlr (screen sharing and screenshots under Sway and labwc) come from the Fedora repos. So does xdg-desktop-portal-gnome, which niri uses to share whole screens or single windows (about 14 MB with its dependencies). File dialogs in niri still use the GTK portal, so it doesn't need Nautilus. It depends on oo7, whose Secret Service stays disabled: KWallet remains the only secret store in every session. Sway and labwc reuse the wlroots library that's already in the image, so together they add about 2 MB.
- Hyprland, its libraries, xdg-desktop-portal-hyprland (screen sharing and screenshots under Hyprland) and hyprland-guiutils (its dialogs and run prompt) come from [AdamiteLinux/adamite-pkgs](https://github.com/AdamiteLinux/adamite-pkgs), which builds them from pinned upstream sources and publishes signed RPMs at `pkgs.adamite.org`. That build still leaves out Hyprland's 48 MB of default wallpapers.
- `hyprpm` (Hyprland plugins) comes from the same signed repo. The image has no compiler: plugins build as your user in a [Space](https://github.com/anatase-org/spaces) named `fedora`, and `hyprpm` loads the result. Set it up once:
  1. Run `mkdir -p ~/HyprpmBuilds`, then `spaces create fedora --no-enable`. Pick the Fedora release Adamite uses (currently 45) and share `HyprpmBuilds`. If you already have that Space, share the folder with `spaces configure fedora`.
  2. Install the plugin headers and compiler in the Space: `spaces enter --root fedora -- sh -c 'curl -fo /etc/yum.repos.d/lutvzn-packages.repo https://pkgs.adamite.org/lutvzn-packages.repo && dnf install adamite-hyprland-plugin-sdk'`.

  Then use `hyprpm add` in a Hyprland session. After a Hyprland upgrade, run `dnf upgrade` in the Space, then `hyprpm update`. `hyprpm` may suggest `adamite check hyprpm`, a tool that isn't in the image yet. Only add repositories you trust: plugins run inside the compositor. Adamite doesn't enable any by default.
- `noctalia.service` starts Noctalia with Hyprland and niri, so you can keep using their own default configs. It never starts in Plasma. If your own config also starts `noctalia`, the service skips itself.
- Noctalia shows the password prompt when an app needs admin rights, such as Fortnite installing Easy Anti-Cheat. Without it, those requests fail at once. It's on in Adamite's fresh Noctalia config; if you already have a Noctalia config, turn it on with `noctalia msg config-set shell.polkit_agent true`.
- The lock screen in Hyprland, niri and labwc is Adamite's own, `adamite-lock`. It looks like the login screen and has the same touch keyboard. Lock with Super+Alt+L in niri, Super+L in labwc, Noctalia's session menu or `systemctl --user start adamite-lock.service`. `adamite-lock-watch.service` also locks before sleep and for `loginctl lock-session`. Noctalia's own lock screen is off in Adamite's fresh Noctalia config. If you already have a Noctalia config, turn it off with `noctalia msg config-set lockscreen.enabled false`; until then both try to lock before sleep, and the first one wins. That also hides Noctalia's lock buttons, so copy the `[[shell.session.actions]]` and `[idle.behavior.lock]` parts of [Adamite's config](./files/noctalia/config.toml) to lock from its menu or when idle.
- Sway and labwc don't start a systemd session, so Adamite's default configs for them start Noctalia themselves. Keep that line if you write your own config.
- A few small Wayland tools from Fedora for these sessions: `wl-copy` and `wl-paste` (clipboard from the terminal), `wlr-randr` and `wdisplays` (set up displays from the command line or a GUI, since Plasma's display settings only work in Plasma), `kanshi` (switches display profiles when you dock; start it from your config), `wl-mirror` (mirror a display), `wtype` (type text from scripts) and `wev` (shows key names for bindings). Clipboard history, night light and idle are left to Noctalia.
- For your own configs without Noctalia: `fuzzel` and `wofi` (launchers), `mako` and `dunst` (notifications), `wlogout` (logout menu), `swaybg` (wallpaper), `swaylock` and `swayidle` (locking and idle), `wlsunset` and `gammastep` (night light), `brightnessctl` and `playerctl` (brightness and media keys), `swappy` (annotate screenshots) and `qt6ct` (Qt theming, used once you set `QT_QPA_PLATFORMTHEME=qt6ct`). None of them starts by itself. mako and dunst don't start on the first notification either, so they can't take over from Plasma's or Noctalia's notifications. Start the one you want from your compositor config (e.g. `exec mako` in Sway).
- Xwayland Video Bridge (screen sharing for X11 apps) only starts in Plasma. Elsewhere its hidden window would be tiled and take up half the screen.

Each session starts with Adamite's default config: [`/etc/xdg/hypr/hyprland.lua`](./files/hypr/hyprland.lua), [`/etc/niri/config.kdl`](./files/niri/config.kdl), [`/etc/sway/config`](./files/sway/config), and [`/etc/xdg/labwc/rc.xml`](./files/labwc/rc.xml) with [`autostart`](./files/labwc/autostart). They are the upstream defaults with these changes:

- foot as the terminal (Super+Q in Hyprland, Super+T in niri, Super+Enter in Sway and labwc) and Noctalia's launcher (Super+R in Hyprland, Super+D in niri and Sway, tapping Super in labwc).
- Hyprland uses its scrolling layout, and apps open maximized, filling the screen up to the bar. Super+Left and Super+Right scroll between them. Super+F, or the app's own maximize button, switches between maximized and a normal window with gaps and borders. Super+Shift+F cycles a window through a third, half, two thirds and full width.
- KWallet unlocks with your login password, as in Plasma, so Brave and other apps find their saved passwords.
- Volume, brightness and media keys and screenshots go through Noctalia.
- Hyprland lets the lock screen come back if it crashes (`misc:allow_session_lock_restore`). Keep that line if you write your own config.
- Sway has no swaybar and no default wallpaper, since Noctalia provides both. Super+Shift+E opens Noctalia's session menu instead of Sway's exit prompt.
- All four share one look that matches Noctalia (see [Colours](#colours)). In Hyprland, Sway and labwc, Noctalia's colours apply instead once you enable that compositor's template in Noctalia's settings. Sway picks them up on reload (Super+Shift+C) and labwc after `labwc -r`.

In niri, **Super+O** opens the overview with app search already focused. Type to see installed apps in the overview, pick one with the arrow keys or Tab, and press Enter to launch. Before you type, the arrow keys move around the overview as usual. Esc closes the overview. **Super+D** still opens the regular Noctalia launcher.

The same plugin shows Noctalia's dock only while the overview is open. Noctalia saves showing or hiding the dock as a setting, so the plugin turns it back on when you log into another Noctalia session, unless you hid it there yourself. If you disable the plugin while the dock is hidden, bring it back with `noctalia msg dock-show`.

Overview search is enabled in Adamite's fresh Noctalia config. If you already have a Noctalia config, keep it and opt in from a running Noctalia session:

```sh
noctalia msg plugins source add adamite path /usr/share/adamite/noctalia-plugins
noctalia msg config-set shell.niri_overview_type_to_launch_enabled false
noctalia msg plugins enable adamite/overview-search
```

Disable any separate overview-search plugin before enabling the bundled one. The bundled plugin updates with the image.

To customize them, copy them to `~/.config/hypr/hyprland.lua`, `~/.config/niri/config.kdl`, `~/.config/sway/config` or `~/.config/labwc/` and edit the copy. From then on, image updates no longer change your config. labwc looks up `rc.xml` and `autostart` separately, so copying only `rc.xml` keeps Adamite's autostart. When a compositor is updated, compare your copy with the new default, since config formats change between releases.

If you copied an older niri config and don't see borders, add `on` inside its `layout` → `border` block.

### Game controllers and the touch keyboard

In niri and Hyprland you can get around with a game controller:

| Control | Does |
|---|---|
| Left stick | Move focus between windows, and to the workspace above or below at the end. Hold it to keep moving. |
| D-pad | Move the focused window the same way. In niri, left and right move its column. |
| L3 (press the left stick) | Open or close the overview in niri. Hyprland has none, so there it opens Noctalia's window switcher: choose with the left stick and press L3 again. |
| R3 (press the right stick) | Open the touch keyboard |
| LB | Hold to dictate with Hex |
| Right stick | Move the mouse pointer |
| RB / RT | Left / right click |

The **touch keyboard** looks like the one on the login screen and in the installer. Without a controller, open it with **Touch Keyboard** in the app launcher, and close it with the small key after the L. With one, the keys show which buttons press them, and B closes it. While it's open, the controller only types. Hold a key for accents, or for the numbers on the top row. It comes from [adamite-tools](https://github.com/AdamiteLinux/adamite-tools) and also works in Sway and labwc, where you open it from the launcher.

Controllers can be plugged in or paired at any time. The controller still works in apps as usual, so a game running in niri or Hyprland would also move the focus: play games in [Gaming Mode](#gaming-mode) instead. To drag windows by touch, hold Super (on a handheld, map a back button to Super) and drag with your finger.

`adamite-gamepad.service` does this. It only starts with niri and Hyprland, runs `adamite-gamepad` from [adamite-tools](https://github.com/AdamiteLinux/adamite-tools), and only reads controllers that your login session already has access to. For the pointer it creates a virtual mouse through `/dev/uinput`, which Steam's device rules (Fedora's `steam-devices`, in both images) let your session use; without that access, everything but the pointer still works. While a window that reads the controller itself has focus (for now Adamite's installer), it leaves the controller to that window. To turn it off: `systemctl --user disable adamite-gamepad.service`.

## Power profiles

[TLP](https://linrunner.de/tlp/) saves battery power, and its `tlp-pd` service lets Noctalia switch between power saver, balanced and performance: from the profile button next to the battery in the bar, or in the control center. TLP also picks a profile by itself when you plug or unplug the charger. Its settings go in `/etc/tlp.d/`. If you already have a Noctalia config, add the `power_profile` widget to your bar in Noctalia's settings.

## Gaming Mode

**Gaming Mode** at the login screen is Steam's console interface in [Gamescope](https://github.com/ValveSoftware/gamescope), like SteamOS and Anatase's Gamemode. The first time, it offers to install Steam from Flathub (`com.valvesoftware.Steam`, about 1 GB); press A, tap or press Enter to install, or B to go back to the login screen. Steam's **Switch to Desktop** ends the session and brings back the login screen, where you pick niri again. The login screen remembers Gaming Mode as your last session.

Gamescope, MangoHud (Steam's performance overlay), udiskie, IBus and switcheroo-control come from Fedora. Valve's SteamOS Manager (the TDP and performance settings in Steam's quick menu) and vpower (battery figures), and Handheld Daemon, come from [adamite-pkgs](https://github.com/AdamiteLinux/adamite-pkgs), built from their upstream sources:

- **TDP and performance:** SteamOS Manager sets them on devices it has a profile for, such as the ROG Ally and Legion Go. Handheld Daemon's own TDP controls are off, so the two don't fight.
- **Handheld controls:** Handheld Daemon runs on every boot and makes built-in controls, including the ROG Ally's extra buttons, one controller Steam knows. Its settings are in hhd-ui, which isn't included.
- **Two GPUs:** on systems with integrated and discrete graphics, Steam and its games use the discrete GPU. For Steam in Hyprland and niri, see [Games on the discrete GPU](#games-on-the-discrete-gpu).
- **Brightness:** Steam's slider works because a udev rule lets anyone write the screen's brightness, as on Anatase. It only changes brightness.
- **SD cards and drives** with ext4, Btrfs or F2FS are mounted while Gaming Mode runs, so Steam can use them as libraries.
- **Power, Wi-Fi and Bluetooth:** Sleep, Restart and Shut Down in Steam's power menu, and its Wi-Fi and Bluetooth settings, work because Steam may talk to logind, NetworkManager and BlueZ, as on Anatase. On handhelds Handheld Daemon supports, such as the ROG Ally, a short press of the power button puts the device to sleep and the next press wakes it back into Steam.

Unlike Anatase, games run on the same Xwayland as Steam: a second one needs Anatase's patched Flatpak. There's no "Return to Gaming Mode" shortcut in niri: log out and pick Gaming Mode at the login screen.

### Games on the discrete GPU

In Hyprland and niri, the desktop stays on its usual GPU and you choose which apps use the discrete one, by starting them with `switcherooctl launch`. `switcherooctl list` shows your GPUs. To always start Steam, and so its games, that way from the launcher and dock, make your own copy of its launcher entry:

```bash
mkdir -p ~/.local/share/applications
sed 's|^Exec=|Exec=switcherooctl launch |' \
    /var/lib/flatpak/exports/share/applications/com.valvesoftware.Steam.desktop \
    > ~/.local/share/applications/com.valvesoftware.Steam.desktop
```

Quit Steam first if it's running. With no discrete GPU, such as an unplugged external one, Steam starts as usual. The discrete GPU can stay awake while Steam is open, which uses more battery. Delete the copy to undo it.

## Frequently Asked Questions
The base image does not include a "Return to Gamemode" shortcut or autologin
settings in Handheld Daemon as they are KDE specific. You can configure your Desktop Environment to autologin to "Gamemode" instead.

Gnome supports selecting a session only if you have a password set (gear on the bottom right), otherwise it automatically logs in and blocks you from accessing the button. This is a Gnome issue.

Anatase uses kwallet for secret management. When you switch desktop environments you will lose your secrets, such as various logins in browsers and your IDE credentials (VS Code uses it for your Github login). The examples use the new secret manager oo7, but it is not ready for KDE at this time. This means you can switch through them without losing your secrets.

Lightdm (the Greeter used by Cinnamon and XFCE) does not respect the panel rotation reported by the kernel, so the Steam Deck has the login screen rotated 90 degrees (other portrait panels as well). They also do not associate the touchscreen correctly, so rotating the screen breaks the touchscreen. It does not re-initialize properly when exiting gamemode so you will get a black screen (PRs welcome if you fix it). Without a virtual keyboard, you cannot log in on handhelds.

Cosmic's first boot dialog does not scale properly on handhelds, so you will not be able to complete it without an external display.

**You can rebase between desktop environments arbitrarily, without reinstalling, and face minimal issues (other than losing your secrets).** If you face any issues when rebasing back to KDE, you can open an issue in this repository.