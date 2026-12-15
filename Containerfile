FROM i.anatase.org/anatase:stable

# Show "Adamite" as the OS name (System Settings, fastfetch).
# Only the display names change: ID, VARIANT_ID and the rest stay Anatase's, so tools and the
# updater that check for Anatase keep working and rebasing back stays clean.
RUN sed -i -e 's/^NAME=.*/NAME="Adamite"/' -e 's/^PRETTY_NAME=.*/PRETTY_NAME="Adamite"/' \
        /usr/lib/os-release

# Do your thing...
# Install btop
# RUN dnf -y install btop

# Install coolercontrol
# RUN . /etc/os-release && \
#     dnf -y copr enable codifryed/CoolerControl && \
#     dnf -y install coolercontrol && \
#     systemctl enable coolercontrold

# Homebrew with brew-proxy, as in secureblue: /home/linuxbrew is owned by a
# dedicated linuxbrew user, and everyone else's `brew` goes through a polkit-gated,
# sandboxed D-Bus daemon, so user processes can't tamper with brew binaries.
# Packages come from secureblue's COPR, are checked against its pinned signing key
# (FEE4 CA50 D940 42B7 D9C4 2B8D 33CC 2522 E091 26A6), and are limited to these
# names. The repo is only used for this build and is not kept in the image.
RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    --mount=type=bind,source=keys,target=/run/adamite-keys \
    bash /tmp/image-packages.sh install homebrew && \
    systemctl enable brew-proxy-setup.service brew-proxy-fix-ownership.service \
        brew-update.timer brew-upgrade.timer

# Nix from Fedora, in multi-user mode with flakes on (Fedora's default nix.conf).
# /nix is read-only in the image, so nix.mount binds /var/lib/nix over it and the store
# survives updates. The daemon only starts on first use, through its socket.
# Fedora's tmpfiles rules still run on the image's /nix before the mount, so create the
# directories they expect here; otherwise they'd fail on the read-only path at boot.
# A one-line SELinux module labels the daemon's socket so systemd may create it;
# SELinux stays enforcing.
COPY files/nix/nix.mount /usr/lib/systemd/system/nix.mount
COPY files/nix/adamite-nix.conf /usr/lib/tmpfiles.d/adamite-nix.conf
RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    --mount=type=bind,source=files/nix/adamite-nix.cil,target=/tmp/adamite-nix.cil \
    bash /tmp/image-packages.sh install nix && \
    semodule -i /tmp/adamite-nix.cil && \
    install -d -m 0755 /nix/var/nix/daemon-socket /nix/var/nix/builds && \
    systemctl enable nix-daemon.socket

# foot from Fedora, with Adamite's config and a launcher that starts a shared
# server on first use. The package owns foot.ini and the menu entry. Its separate
# client and server entries are hidden from menus and search, since Foot does both.
RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    bash /tmp/image-packages.sh install foot && \
    cd /usr/share/applications && \
    sed -i 's/^Exec=foot$/Exec=adamite-foot/' foot.desktop && \
    grep -qx 'Exec=adamite-foot' foot.desktop && \
    for f in footclient.desktop foot-server.desktop; do \
        ! grep -q '^NoDisplay=' "$f" && \
        sed -i '/^\[Desktop Entry\]$/a NoDisplay=true' "$f" && \
        test "$(grep -c '^NoDisplay=true$' "$f")" = 1 || exit 1; \
    done
COPY files/foot/foot.ini /etc/xdg/foot/foot.ini
COPY --chmod=0755 files/foot/adamite-foot /usr/bin/adamite-foot
COPY files/foot/adamite-foot@.socket files/foot/adamite-foot@.service /usr/lib/systemd/user/

# Brave Origin, Brave without the extras. It comes from Brave's RPM repo, is checked
# against Brave's pinned release keys (DBF1 A116 C220 B8C7 164F 9823 0686 B784 2003 8257
# and its two successors), and is limited to these names. The repo is only used for
# this build, so Brave updates arrive with image rebuilds.
# The RPM installs to /opt, which is /var/opt here and gets wiped by the cleanup step,
# so move it to /usr/lib/opt and link it back at boot, like rpm-ostree does.
# Chromium only picks KWallet on its own under Plasma; in the other sessions it
# stores passwords and cookies unencrypted and can't read the ones Plasma saved. So
# the launcher always asks for KWallet. A --password-store flag passed by hand wins.
RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    --mount=type=bind,source=keys,target=/run/adamite-keys \
    mkdir -p /var/opt && \
    bash /tmp/image-packages.sh install brave && \
    mkdir -p /usr/lib/opt && \
    mv /var/opt/brave.com /usr/lib/opt/brave.com && \
    echo 'L /var/opt/brave.com - - - - /usr/lib/opt/brave.com' > /usr/lib/tmpfiles.d/brave-origin.conf && \
    sed -i 's|^"$HERE/brave" "$@"|"$HERE/brave" --password-store=kwallet6 "$@"|' \
        /usr/lib/opt/brave.com/brave-origin/brave-origin && \
    grep -q -- '--password-store=kwallet6' /usr/lib/opt/brave.com/brave-origin/brave-origin

# NetBird, a WireGuard mesh VPN. It comes from NetBird's RPM repo; packages and repo
# metadata are checked against its pinned key (AA9C 09AA 9DEA 2F58 112B 40DF DFFE AB2F
# D267 A61F), and the repo is only used for this build. Its install script runs
# `netbird service install/start`, which fails in a build, so skip scripts and ship the
# unit it would have written. Keep /etc/sysconfig/netbird root-only like the script
# does, since it can hold a token PIN.
COPY files/netbird.service /usr/lib/systemd/system/netbird.service
RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    --mount=type=bind,source=keys,target=/run/adamite-keys \
    bash /tmp/image-packages.sh install netbird && \
    chmod 0600 /etc/sysconfig/netbird && \
    systemctl enable netbird.service

# Noctalia shell with Hyprland and niri, as extra sessions next to Plasma in SDDM.
# Noctalia, niri and xwayland-satellite come from Fedora. Hyprland, hyprpm, the
# Hyprland libraries, its portal (screen sharing, screenshots) and GUI utils
# (dialogs) come from github.com/lutvzn/adamite-pkgs, built from pinned upstream
# sources on GitHub Actions.
# Packages and repo metadata are checked against its pinned key (A7CC 0893 6B30 B427
# 873E 2B2D 15DF 8D57 EA7D 3A64), the repo is limited to these names, and it is only
# used for this build.
# Default configs for both, set up for foot, Noctalia and KWallet. Hyprland and niri
# only use them while ~/.config/hypr/hyprland.lua or ~/.config/niri/config.kdl is missing.
# They are based on Hyprland 0.57.2's and niri 26.04's defaults; recheck them on upgrades.
# Xwayland Video Bridge is a Plasma tool, but its autostart entry runs in every session
# that starts XDG autostart (niri, Hyprland), where its hidden window gets tiled and
# takes up half the screen. A drop-in in /usr limits it to Plasma without touching
# Anatase's /etc entry.
# Noctalia has no system-wide config, so a user tmpfiles rule copies Adamite's look
# (bar, wallpaper and turquoise palette) to ~/.config/noctalia at login, if that's missing or empty.
# The bundled overview plugin stays in the image so updates don't replace anything in a user's home.
# niri shares screens and windows through xdg-desktop-portal-gnome. File dialogs stay on
# the GTK portal, since GNOME's portal would need Nautilus for them. The portal depends on
# oo7, whose Secret Service must stay off so KWallet remains the only one; the build fails
# if a preset ever enables it.
# In niri, a game controller moves focus and windows, and its right stick moves a virtual mouse
# (adamite-niri-gamepad). It only reads controllers the session already has access to, and makes
# the mouse through /dev/uinput, which Anatase's Steam device rules already open to the session.
COPY files/noctalia.service /usr/lib/systemd/user/noctalia.service
COPY files/xwaylandvideobridge-plasma-only.conf \
     /usr/lib/systemd/user/app-org.kde.xwaylandvideobridge@autostart.service.d/plasma-only.conf
COPY files/hypr/hyprland.lua /etc/xdg/hypr/hyprland.lua
COPY files/niri/config.kdl /etc/niri/config.kdl
COPY --chmod=0755 files/niri/adamite-niri-gamepad /usr/libexec/adamite-niri-gamepad
COPY files/niri/adamite-niri-gamepad.service /usr/lib/systemd/user/adamite-niri-gamepad.service
COPY files/noctalia/config.toml /usr/share/adamite/noctalia/config.toml
COPY files/noctalia/palettes/ /usr/share/adamite/noctalia/palettes/
COPY files/noctalia/plugins/ /usr/share/adamite/noctalia-plugins/
COPY files/noctalia/adamite-noctalia.conf /usr/share/user-tmpfiles.d/adamite-noctalia.conf
RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    --mount=type=bind,source=keys,target=/run/adamite-keys \
    bash /tmp/image-packages.sh install sessions && \
    systemctl --global enable noctalia.service adamite-niri-gamepad.service && \
    f=/usr/share/xdg-desktop-portal/niri-portals.conf && \
    ! grep -q FileChooser "$f" && \
    sed -i '/^default=/a org.freedesktop.impl.portal.FileChooser=gtk;' "$f" && \
    test "$(grep -c '^org.freedesktop.impl.portal.FileChooser=gtk;$' "$f")" = 1 && \
    test "$(systemctl --global is-enabled oo7-daemon.service)" = disabled

# Sway (tiling) and labwc (stacking) as two more Noctalia sessions, from Fedora. Both
# use the wlroots that's already in the image, so they add about 2 MB.
# xdg-desktop-portal-wlr handles screen sharing and screenshots in both.
# sway-config-minimal is the Sway config package without extra dependencies (the
# upstream one pulls in swaybg and 5 MB of wallpapers). Neither it nor Fedora's labwc
# ships a login screen entry, so ship those too.
# The default configs are set up for foot, Noctalia and KWallet, and start Noctalia
# themselves. labwc's turquoise theme is named noctalia so Noctalia's own takes over once
# its Labwc template is enabled. They're copied after the install, since sway-config-minimal owns
# /etc/sway/config. Sway and labwc only use them while ~/.config/sway/config or
# ~/.config/labwc/rc.xml and autostart are missing. They are based on Sway 1.12's and
# labwc 0.20's defaults; recheck them on upgrades.
RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    bash /tmp/image-packages.sh install sway-labwc
COPY files/wayland-sessions/sway.desktop files/wayland-sessions/labwc.desktop \
     /usr/share/wayland-sessions/
COPY files/sway/config /etc/sway/config
COPY files/labwc/rc.xml files/labwc/autostart /etc/xdg/labwc/
COPY files/labwc/themerc /usr/share/themes/noctalia/openbox-3/themerc

# Let KDE apps in the four extra login sessions read the Adamite Dark palette.
COPY files/adamite-qt-theme.sh /etc/profile.d/adamite-qt-theme.sh

# Small Wayland tools for the non-Plasma sessions, from Fedora (about 4 MB together).
# Some fill gaps Noctalia doesn't cover: command-line clipboard (wl-clipboard), display
# setup (wlr-randr, kanshi, wdisplays) and mirroring (wl-mirror), typing from scripts
# (wtype) and finding key names for bindings (wev). The rest are common picks for
# people who write their own configs without Noctalia: launchers (fuzzel, wofi),
# notifications (mako, dunst), a logout menu (wlogout), a wallpaper (swaybg), locking
# and idle (swaylock, swayidle), night light (wlsunset, gammastep), brightness and
# media keys (brightnessctl, playerctl), screenshot editing (swappy) and Qt theming
# (qt6ct, only used when QT_QPA_PLATFORMTHEME=qt6ct).
# None of them starts on its own. mako and dunst would otherwise be started by D-Bus
# for the first notification, racing Plasma and Noctalia for the notification name and
# breaking their notifications, so drop that and leave starting them to the user's config.
RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    bash /tmp/image-packages.sh install wayland-tools && \
    rm /usr/share/dbus-1/services/fr.emersion.mako.service \
       /usr/share/dbus-1/services/org.knopwob.dunst.service

# ffmpeg with H.264 and H.265 encoding and hardware acceleration, from the same repo.
# Fedora's ffmpeg-free leaves out x264 and x265, and full builds need RPM Fusion, so
# github.com/lutvzn/adamite-pkgs builds them in. Its own copy of ffmpeg's libraries sits
# in /usr/lib64/ffmpeg-full, used only by ffmpeg and ffprobe, so the libav*-free
# libraries Anatase ships stay as they are.
RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    --mount=type=bind,source=keys,target=/run/adamite-keys \
    bash /tmp/image-packages.sh install ffmpeg

# Hex (anoma.ly/hex), local voice dictation. It isn't in Fedora and has no repo, and its
# RPM is unsigned, so it comes from a pinned GitHub release checked by sha256 and only
# updates when this pin is bumped. Its dependencies are already in Anatase. hex.service
# stays disabled: opening Hex starts it, and its "Launch at login" option enables it.
# Outside Plasma it types through wtype and wl-copy, installed above.
RUN v=3.8.1 && \
    curl -fsSLo /tmp/hex.rpm \
        "https://github.com/anomalyco/hex/releases/download/v$v/hex-$v-linux-x64.rpm" && \
    echo '752b5a1c204bee98fa60e93736702e8e1c1d4d210da4830e90e1e89cb74216de  /tmp/hex.rpm' | \
        sha256sum -c --quiet && \
    dnf -y install --setopt=install_weak_deps=False /tmp/hex.rpm && \
    rm /tmp/hex.rpm

# Bitmap Noto Color Emoji and JetBrains Mono Nerd Font (Mono, four styles). Neither is in
# Fedora, whose emoji font is the vector (COLRv1) one that foot can't draw, so both come
# from pinned upstream releases checked by sha256.
# The bitmap font has the same family name as Fedora's, which Anatase ships, so a
# fontconfig rule hides Fedora's file. The checks fail the build if either font loses.
COPY files/fontconfig/50-adamite-bitmap-emoji.conf /etc/fonts/conf.d/
RUN emoji=https://raw.githubusercontent.com/googlefonts/noto-emoji/v2026-09-24-unicode18_0/2D/fonts && \
    nerd=https://github.com/ryanoasis/nerd-fonts/releases/download/v3.5.1/JetBrainsMono.tar.xz && \
    e=/usr/share/fonts/adamite/noto-color-emoji && j=/usr/share/fonts/adamite/jetbrains-mono-nerd && \
    mkdir -p "$e" "$j" && \
    curl -fsSLo "$e/NotoColorEmoji.ttf" "$emoji/NotoColorEmoji.ttf" && \
    curl -fsSLo "$e/LICENSE" "$emoji/LICENSE" && \
    curl -fsSLo /tmp/nerd.tar.xz "$nerd" && \
    printf '%s  %s\n' \
        15671215ab769fdc7162a045d56fd7d7e477c51b04e6b3c761d914d8fdd6cc44 "$e/NotoColorEmoji.ttf" \
        6a73f9541c2de74158c0e7cf6b0a58ef774f5a780bf191f2d7ec9cc53efe2bf2 "$e/LICENSE" \
        04d5e8f903693f9dd13e16f867e994834e681eb3c72c0d337a770dcda09010cf /tmp/nerd.tar.xz | \
        sha256sum -c --quiet && \
    tar -xJf /tmp/nerd.tar.xz -C "$j" OFL.txt \
        JetBrainsMonoNerdFontMono-Regular.ttf JetBrainsMonoNerdFontMono-Bold.ttf \
        JetBrainsMonoNerdFontMono-Italic.ttf JetBrainsMonoNerdFontMono-BoldItalic.ttf && \
    rm /tmp/nerd.tar.xz && \
    fc-cache -f && \
    test "$(fc-match -f '%{file}' emoji)" = "$e/NotoColorEmoji.ttf" && \
    test "$(fc-match -f '%{file}' 'JetBrainsMono Nerd Font Mono')" = "$j/JetBrainsMonoNerdFontMono-Regular.ttf"

# Adamite's bipyramid logo in place of Anatase's: icons, Plasma splash, Plymouth, Steam's
# update screen and Fastfetch. The files keep Anatase's names, so everything that looks
# them up, including LOGO= in os-release, works unchanged. The initramfs isn't rebuilt, so
# the early boot splash can still show Anatase's logo. Sources are in res/branding.
COPY files/branding/ /

# Adamite's turquoise Plasma themes (dark and light) with their colour schemes, based on
# Breeze's. They sit next to Anatase's themes, which stay as they are, but are the default.
# Anatase's default accent has to go too, since Plasma tints every theme with it. The greps
# fail the build if Anatase changes these defaults, so this gets rechecked. The test does
# the same for the themes' wallpaper, KDE's Scarlet Tree, which Anatase already ships.
COPY files/plasma/ /
# KDE apps such as Dolphin read the palette entries directly, not just its name.
RUN awk '/^\[/ { palette = /^\[Color(Effects|s):/ } palette' \
        /usr/share/color-schemes/AdamiteDark.colors >> /etc/xdg/kdeglobals

RUN f=/usr/share/kde-settings/kde-profile/default/xdg/kdeglobals && \
    sed -i -e '/^AccentColor=/d' \
        -e 's/^ColorScheme=AnataseDark$/ColorScheme=AdamiteDark/' \
        -e '/LookAndFeel/s/=org\.anatase\.anatase/=org.adamite.adamite/' "$f" && \
    grep -qx 'ColorScheme=AdamiteDark' "$f" && \
    grep -qx 'LookAndFeelPackage=org.adamite.adamite.desktop' "$f" && \
    grep -qx 'DefaultDarkLookAndFeel=org.adamite.adamite.desktop' "$f" && \
    grep -qx 'DefaultLightLookAndFeel=org.adamite.adamitelight.desktop' "$f" && \
    test -d /usr/share/wallpapers/ScarletTree

# Scarlet Tree on the lock and login screens too. They set their wallpaper themselves
# instead of following the theme. The login screen's drop-ins rank below this file, so it
# has to be edited. Its colours come from files/plasma/etc/xdg/kdeglobals.
RUN for f in /usr/share/kde-settings/kde-profile/default/xdg/kscreenlockerrc \
        /usr/lib/plasmalogin/defaults.conf; do \
        sed -i 's|/usr/share/wallpapers/Fedora/|/usr/share/wallpapers/ScarletTree/|' "$f" && \
        grep -qx 'Image=file:///usr/share/wallpapers/ScarletTree/' "$f" || exit 1; \
    done

# Fastfetch labels in the logo's turquoise instead of yellow.
RUN sed -i -E 's/"(keys|title)": "@3"/"\1": "38;2;64;224;208"/' /etc/xdg/fastfetch/config.jsonc

# Keep Bash as the default instead of automatically switching to zsh.
COPY files/00-adamite-bash.sh /etc/profile.d/00-adamite-bash.sh

# Cleanup (leave this here)
RUN rm -rf /var && \
    mkdir -p /var/tmp
