# Adamite: Fedora's own bootc image with niri and Noctalia, and no KDE. Anatase-based systems
# can't switch to it; it installs fresh from the ISO.
# Build it with:
#   podman build -f Containerfile -t localhost/adamite .

FROM registry.fedoraproject.org/fedora-bootc:45@sha256:ef0ad199732856bdd634bcca5e41ef3ae44ce796fba6a64359813ab4338746b2

RUN sed -i -e 's/^NAME=.*/NAME="Adamite"/' -e 's/^PRETTY_NAME=.*/PRETTY_NAME="Adamite (experimental)"/' \
        /usr/lib/os-release

# A touch and controller prompt for when the TPM can't unlock the disk, in place of systemd's text
# one, which starts if this fails. It comes before the kernel, whose initramfs it goes in.
COPY files/fedora-bootc/60-adamite-unlock.conf /usr/lib/dracut/dracut.conf.d/60-adamite-unlock.conf
RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    --mount=type=bind,source=keys,target=/run/adamite-keys \
    bash /tmp/image-packages.sh install unlock

# Swap Fedora's kernel for the Open Gaming Collective's. It and the open NVIDIA modules below come
# from one pinned image, so they always match. Universal Blue builds and signs both, with a key
# Easy Anti-Cheat v2 accepts; with Secure Boot on, a PC only starts this kernel once that key is
# enrolled. Mounted straight from the image, not a build stage: podman's cleanup of a stage in a
# --squash build sometimes fails with "identifier is not an image". Installing the kernel also
# builds its initramfs. An image may only hold one kernel, and nothing in /boot.
RUN --mount=type=bind,from=ghcr.io/ublue-os/akmods-nvidia-open:ogc-45-7.3.9-ogc2.1.fc45.x86_64@sha256:04914471551eea2cc764a3a872af5433822055e51c41ac752ccc7f6f30ae0dd9,source=/kernel-rpms,target=/tmp/kernel \
    rpm --erase --nodeps kernel kernel-core kernel-modules kernel-modules-core && \
    rm -rf /usr/lib/modules/* && \
    dnf -y install --setopt=install_weak_deps=False /tmp/kernel/kernel-{,core-,modules-}[0-9]*.rpm && \
    rm -f /boot/.vmlinuz-*.hmac && \
    test -s /usr/lib/modules/*/initramfs.img

# What a laptop needs on top of fedora-bootc: graphics, sound, Wi-Fi, Bluetooth, a firewall,
# heat and power management (tlp-pd lets Noctalia switch power profiles), fingerprint readers,
# Flatpak, fonts and fastfetch. The firmware list covers Intel laptops; fedora-bootc
# already has the GPU firmware.
RUN dnf -y install --setopt=install_weak_deps=False \
        mesa-dri-drivers mesa-vulkan-drivers mesa-va-drivers libva-intel-media-driver \
        pipewire pipewire-pulseaudio pipewire-alsa wireplumber rtkit alsa-ucm alsa-sof-firmware \
        NetworkManager-wifi wireless-regdb iwlwifi-mld-firmware iwlwifi-mvm-firmware \
        bluez iwlbluetooth-firmware firewalld thermald upower tlp tlp-pd zram-generator-defaults \
        fprintd fprintd-pam \
        flatpak xdg-utils xdg-user-dirs xdg-desktop-portal-gtk \
        glibc-langpack-en google-noto-sans-vf-fonts google-noto-sans-mono-vf-fonts \
        default-fonts-cjk-sans default-fonts-other-sans zsh fastfetch

# Distrobox replaces Fedora's toolbox, which fedora-bootc ships. It runs any distro's container
# with the podman already here, and its own launcher and config come with the package. Nothing
# else needs toolbox, so it goes.
RUN dnf -y install --setopt=install_weak_deps=False distrobox && \
    dnf -y remove toolbox && \
    ! rpm -q toolbox

# Only what the driver needs: no 32-bit libraries or CUDA tools. Flatpak apps such as Steam
# bring their own copy. The driver's SELinux policy isn't in that image, so it comes from the
# driver's packager, negativo17, checked against its pinned key
# (0C5D 0F47 0484 AE2F C40A 9B65 97F3 0089 93E8 909B).
RUN --mount=type=bind,from=ghcr.io/ublue-os/akmods-nvidia-open:ogc-45-7.3.9-ogc2.1.fc45.x86_64@sha256:04914471551eea2cc764a3a872af5433822055e51c41ac752ccc7f6f30ae0dd9,source=/rpms,target=/tmp/nvidia \
    --mount=type=bind,source=keys,target=/run/adamite-keys \
    kernel=$(ls /usr/lib/modules) && \
    dnf -y install --setopt=install_weak_deps=False \
        --repofrompath='negativo17,https://negativo17.org/repos/nvidia/fedora-$releasever/$basearch/' \
        --setopt=negativo17.gpgcheck=1 \
        --setopt=negativo17.gpgkey=file:///run/adamite-keys/negativo17.gpg \
        --setopt=negativo17.includepkgs=nvidia-driver-selinux \
        /tmp/nvidia/kmods/kmod-nvidia-"$kernel"-*.rpm \
        /tmp/nvidia/nvidia/nvidia-{driver,driver-libs,driver-cuda-libs,driver-common,modprobe}-[0-9]*.x86_64.rpm \
        /tmp/nvidia/nvidia/nvidia-kmod-common-[0-9]*.noarch.rpm && \
    depmod "$kernel" && \
    modinfo -k "$kernel" -F signer nvidia | grep -qx 'ublue kernel'
COPY files/fedora-bootc/10-adamite-kargs.toml /usr/lib/bootc/kargs.d/10-adamite.toml
COPY files/fedora-bootc/systemd-remount-fs.conf /usr/lib/systemd/system/systemd-remount-fs.service.d/10-adamite.conf

# Adamite's own login screen, which has a touch keyboard. It brings greetd, whose PAM setup already
# calls pam_oo7, which unlocks the oo7 keyring with the login password.
RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    --mount=type=bind,source=keys,target=/run/adamite-keys \
    bash /tmp/image-packages.sh install greeter && \
    bash /tmp/image-packages.sh install toolkit && \
    bash /tmp/image-packages.sh install installer && \
    dnf -y install --setopt=install_weak_deps=False \
        oo7-daemon oo7-portal pam_oo7 Thunar gnome-disk-utility f45-backgrounds-base && \
    systemctl --global enable oo7-daemon.service
COPY files/fedora-bootc/greetd.toml /etc/greetd/config.toml
COPY files/fedora-bootc/greetd-fallback.conf /usr/lib/systemd/system/greetd.service.d/10-adamite.conf

COPY files/noctalia.service /usr/lib/systemd/user/noctalia.service
COPY files/hypr/hyprland.lua /etc/xdg/hypr/hyprland.lua
COPY files/niri/config.kdl /etc/niri/config.kdl
COPY files/gamepad/adamite-gamepad.service /usr/lib/systemd/user/adamite-gamepad.service
COPY files/noctalia/config.toml /usr/share/adamite/noctalia/config.toml
COPY files/noctalia/palettes/ /usr/share/adamite/noctalia/palettes/
COPY files/noctalia/plugins/ /usr/share/adamite/noctalia-plugins/
COPY files/noctalia/adamite-noctalia.conf /usr/share/user-tmpfiles.d/adamite-noctalia.conf
RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    --mount=type=bind,source=keys,target=/run/adamite-keys \
    bash /tmp/image-packages.sh install sessions && \
    systemctl --global enable noctalia.service adamite-gamepad.service && \
    f=/usr/share/xdg-desktop-portal/niri-portals.conf && \
    ! grep -q FileChooser "$f" && \
    sed -i '/^default=/a org.freedesktop.impl.portal.FileChooser=gtk;' "$f" && \
    test "$(grep -c '^org.freedesktop.impl.portal.FileChooser=gtk;$' "$f")" = 1

# Fedora's Steam device rules, as Anatase has: they give the logged-in session /dev/uinput, for the
# controller's stick mouse in niri and Hyprland, and access to Steam's own controllers.
RUN dnf -y install --setopt=install_weak_deps=False steam-devices

# Gaming Mode, a login screen session like Anatase's Gamemode: Steam's console interface in
# Gamescope, with SteamOS Manager for TDP and Handheld Daemon for handheld controls. Steam itself
# comes from Flathub the first time the session starts.
RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    --mount=type=bind,source=keys,target=/run/adamite-keys \
    bash /tmp/image-packages.sh install gamemode
COPY files/gamemode/gamemode.desktop /usr/share/wayland-sessions/
COPY --chmod=0755 files/gamemode/adamite-gamemode-session files/gamemode/adamite-gamemode-steam \
    files/gamemode/adamite-gamemode-preflight /usr/libexec/
COPY files/gamemode/udiskie.yml /usr/share/adamite/gamemode/
COPY files/gamemode/70-adamite-backlight.rules /usr/lib/udev/rules.d/
COPY files/gamemode/hhd-adamite.conf /usr/lib/systemd/system/hhd.service.d/adamite.conf

RUN dnf -y install --setopt=install_weak_deps=False labwc xdg-desktop-portal-wlr
COPY files/wayland-sessions/labwc.desktop /usr/share/wayland-sessions/
COPY files/labwc/rc.xml files/labwc/autostart /etc/xdg/labwc/
COPY files/labwc/themerc /usr/share/themes/noctalia/openbox-3/themerc
COPY files/fedora-bootc/labwc-session.target /usr/lib/systemd/user/labwc-session.target
RUN printf '\n%s\n' 'systemctl --user start labwc-session.target' >> /etc/xdg/labwc/autostart && \
    echo 'systemctl --user stop graphical-session.target' > /etc/xdg/labwc/shutdown

# Lock with Adamite's own lock screen, which comes with the greeter: this locks before sleep and when logind asks.
# Noctalia's is off in its config. This fails if the greeter is too old to have it, so that no image is without one.
RUN systemctl --global enable adamite-lock-watch.service && \
    systemctl --global add-wants labwc-session.target adamite-lock-watch.service

# The configs above are shared with the KDE-based Adamite. Take out KWallet, and use Thunar,
# Fedora's wallpaper and oo7 here.
RUN cd /etc && \
    sed -i '/^-- Hand the login password to KWallet/,/^end)$/d; s/"dolphin"/"thunar"/' xdg/hypr/hyprland.lua && \
    sed -i '/Hand the login password to KWallet/,/pam_kwallet_init/d' niri/config.kdl xdg/labwc/autostart && \
    sed -i '/ KWallet unlocked with your login/d' xdg/hypr/hyprland.lua niri/config.kdl && \
    sed -i -e "s/^# Scarlet Tree's .*/# Fedora's wallpaper, the night version/" \
        -e 's|^path = .*ScarletTree.*|path = "/usr/share/backgrounds/f45/default/f45-01-night.jxl"|' \
        /usr/share/adamite/noctalia/config.toml && \
    test -f "$(sed -n 's/^path = "\(.*\)"$/\1/p' /usr/share/adamite/noctalia/config.toml)" && \
    for f in hyprland labwc niri; do \
        f=/usr/share/xdg-desktop-portal/$f-portals.conf && \
        sed -i -e '/portal\.Secret=/d' -e '/^default=/a org.freedesktop.impl.portal.Secret=oo7-portal' "$f" && \
        grep -qx 'org.freedesktop.impl.portal.Secret=oo7-portal' "$f" || exit 1; \
    done && \
    ! grep -riE 'kwallet|dolphin|ScarletTree|plasma' xdg/hypr niri xdg/labwc /usr/share/adamite

# Start the desktop portal with the session. Otherwise the first app to use it starts it, and
# that app's keyring request fails because it comes before the oo7 backend is ready.
RUN systemctl --global add-wants graphical-session.target xdg-desktop-portal.service

# Dark by default: settings.ini is for GTK 3 apps such as Thunar, color-scheme for GTK 4,
# Flatpak apps and browsers. Users can still change both.
RUN mkdir -p /etc/gtk-3.0 && test ! -e /etc/gtk-3.0/settings.ini && \
    printf '[Settings]\ngtk-application-prefer-dark-theme=1\n' > /etc/gtk-3.0/settings.ini && \
    printf "[org.gnome.desktop.interface]\ncolor-scheme='prefer-dark'\n" \
        > /usr/share/glib-2.0/schemas/zz-adamite.gschema.override && \
    glib-compile-schemas --strict /usr/share/glib-2.0/schemas && \
    test "$(GSETTINGS_BACKEND=memory gsettings get org.gnome.desktop.interface color-scheme)" = "'prefer-dark'"

# Adamite has its own lock screen, and Noctalia draws the wallpaper. swayidle stays: the greeter needs it to turn
# the screen off and the lock screen to lock before sleep, so removing it would remove the greeter too.
RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    bash /tmp/image-packages.sh install wayland-tools && \
    dnf -y remove swaylock swaybg && \
    rm /usr/share/dbus-1/services/fr.emersion.mako.service \
       /usr/share/dbus-1/services/org.knopwob.dunst.service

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
# The font it names isn't in this image; use the one installed below.
RUN sed -i 's/^font=MesloLGS NF:/font=JetBrainsMono Nerd Font Mono:/' /etc/xdg/foot/foot.ini && \
    grep -q '^font=JetBrainsMono' /etc/xdg/foot/foot.ini
COPY --chmod=0755 files/foot/adamite-foot /usr/bin/adamite-foot
COPY files/foot/adamite-foot@.socket files/foot/adamite-foot@.service /usr/lib/systemd/user/

# Outside GNOME and KDE, Brave stores passwords unprotected unless it is told to use the keyring.
RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    --mount=type=bind,source=keys,target=/run/adamite-keys \
    bash /tmp/image-packages.sh install brave && \
    sed -i 's|^"$HERE/brave" "$@"|"$HERE/brave" --password-store=gnome-libsecret "$@"|' \
        /opt/brave.com/brave-origin/brave-origin && \
    grep -q -- '--password-store=gnome-libsecret' /opt/brave.com/brave-origin/brave-origin

RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    --mount=type=bind,source=keys,target=/run/adamite-keys \
    bash /tmp/image-packages.sh install homebrew && \
    systemctl enable brew-proxy-setup.service brew-proxy-fix-ownership.service \
        brew-update.timer brew-upgrade.timer

COPY files/nix/nix.mount /usr/lib/systemd/system/nix.mount
COPY files/nix/adamite-nix.conf /usr/lib/tmpfiles.d/adamite-nix.conf
COPY --chmod=0755 files/nix/adamite-nix-gpu /usr/bin/adamite-nix-gpu
COPY files/nix/adamite-nix-gpu.service files/nix/adamite-nix-gpu.timer /usr/lib/systemd/system/
# Nix's Vulkan loader reads this file too. With its full path, Nix apps load the host's NVIDIA
# driver on top of the one from adamite-nix-gpu and crash; the bare name finds the one already loaded.
RUN sed -i 's|"/usr/lib64/libGLX_nvidia.so.0"|"libGLX_nvidia.so.0"|' /usr/share/vulkan/icd.d/nvidia_icd.x86_64.json && \
    grep -q '"libGLX_nvidia.so.0"' /usr/share/vulkan/icd.d/nvidia_icd.x86_64.json
RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    --mount=type=bind,source=files/nix/adamite-nix.cil,target=/tmp/adamite-nix.cil \
    bash /tmp/image-packages.sh install nix && \
    semodule -i /tmp/adamite-nix.cil && \
    install -d -m 0755 /nix/var/nix/daemon-socket /nix/var/nix/builds && \
    systemctl enable nix-daemon.socket

# The root half of `adamite nap`, which is in adamite-toolkit. Not enabled: a nap starts and stops it.
COPY --chmod=0755 files/nap/adamite-nap-usb /usr/libexec/adamite-nap-usb
COPY files/nap/adamite-nap-usb.service /usr/lib/systemd/system/
COPY files/nap/50-adamite-nap.rules /usr/share/polkit-1/rules.d/

COPY files/netbird.service /usr/lib/systemd/system/netbird.service
RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    --mount=type=bind,source=keys,target=/run/adamite-keys \
    bash /tmp/image-packages.sh install netbird && \
    chmod 0600 /etc/sysconfig/netbird && \
    systemctl enable netbird.service

RUN --mount=type=bind,source=.github/scripts/image-packages.sh,target=/tmp/image-packages.sh \
    --mount=type=bind,source=keys,target=/run/adamite-keys \
    bash /tmp/image-packages.sh install ffmpeg

# Hex (voice dictation), Blood beta. Fedora has no package and the vendor's .deb doesn't
# install here, so this unpacks the tarball into /opt, as the .deb does. Pinned by sha256, which is
# also in the address: desktop/beta/linux-x64-tar, which redirects to the newest one, changes with every beta.
COPY files/hex/blood-hex.desktop /usr/share/applications/
COPY files/hex/blood-hex.png /usr/share/icons/hicolor/512x512/apps/
RUN curl -fsSLo /tmp/hex.tar.gz https://anoma.ly/release/hex/files/22bc0875cc80088281c16d5b099ce2c59548956a057fa5ff51817e098f8d6c97/Hex-linux-x64.tar.gz && \
    echo '22bc0875cc80088281c16d5b099ce2c59548956a057fa5ff51817e098f8d6c97  /tmp/hex.tar.gz' | \
        sha256sum -c --quiet && \
    mkdir -p /opt/blood-hex && \
    tar -xzf /tmp/hex.tar.gz -C /opt/blood-hex --strip-components=1 && \
    ln -s /opt/blood-hex/bin/blood-hex /usr/bin/blood-hex && \
    rm /tmp/hex.tar.gz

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

COPY files/branding/usr/share/fastfetch/ /usr/share/fastfetch/
COPY files/fedora-bootc/fastfetch.jsonc /etc/xdg/fastfetch/config.jsonc

# fedora-bootc can run programs built for 17 kinds of processor. Keep ARM, x86, RISC-V and
# LoongArch. qemu-user-static is empty and only requires all of them.
# The Amazon cloud library is only there so that sos can upload its reports to Amazon S3.
RUN dnf -y remove qemu-user-static \
        qemu-user-static-{alpha,hexagon,hppa,m68k,microblaze,mips,or1k,ppc,s390x,sh4,sparc,xtensa} \
        python3-boto3 python3-botocore python3-s3transfer

# Flathub, with no apps from it until asked: the launcher entry runs `adamite install bazaar`.
COPY files/flatpak/flathub.flatpakrepo /etc/flatpak/remotes.d/flathub.flatpakrepo
COPY files/flatpak/adamite-install-bazaar.desktop /usr/share/applications/

# The ISO starts this image as its live system. These only act there: they log liveuser into niri with
# Adamite's installer open, and pack the image for installing without the internet.
COPY files/fedora-bootc/live/adamite-live-setup.service /usr/lib/systemd/system/
COPY --chmod=0755 files/fedora-bootc/live/adamite-live-setup files/fedora-bootc/live/adamite-live-image \
    files/fedora-bootc/live/adamite-installer-live /usr/libexec/
COPY files/fedora-bootc/live/install-adamite.desktop /usr/share/adamite/live/

# Last, since it names units from the packages above.
COPY files/fedora-bootc/10-adamite.preset /usr/lib/systemd/system-preset/10-adamite.preset
RUN systemctl preset $(awk '/^(en|dis)able/ { print $2 }' /usr/lib/systemd/system-preset/10-adamite.preset)

# Installs without a /boot partition keep /boot on the root filesystem, bind-mounted by ostree.
# systemd-gpt-auto-generator then puts an idle-expiring EFI automount over it, and applying an
# update at shutdown fails ("Remounting /boot read-write: Invalid argument"). A mask in /usr/lib
# outranks the generator's late unit. bootupd mounts the EFI partition itself when it needs it.
RUN ln -s /dev/null /usr/lib/systemd/system/boot.automount

# Fail if a package brings KDE or Qt back in.
RUN ! rpm -qa | grep -iE '^(kf[56]|kde|plasma|breeze|dolphin|kio|kwin|kwallet|pam-kwallet|qt[56])'

# Cleanup (leave this here)
RUN rm -rf /var && \
    mkdir -p /var/tmp
