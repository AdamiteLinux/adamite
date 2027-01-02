#!/usr/bin/env bash
set -euo pipefail

fail() {
    printf 'image-packages: %s\n' "$*" >&2
    exit 1
}

add_repo() {
    local id=$1 url=$2 key=$keys_dir/$3 allowed=$4
    [[ -r $key ]] || fail "missing repository key: $key"
    dnf_options+=(
        "--repofrompath=$id,$url"
        "--setopt=$id.gpgcheck=1"
        "--setopt=$id.gpgkey=file://$key"
        "--setopt=$id.includepkgs=$allowed"
    )
    if [[ ${5:-} == signed-metadata ]]; then
        dnf_options+=("--setopt=$id.repo_gpgcheck=1")
    fi
}

# DNF, not Bash, expands the repository URL variables.
# shellcheck disable=SC2016
add_adamite_repo() {
    add_repo lutvzn 'https://pkgs.adamite.org/fedora/$releasever/$basearch/' \
        lutvzn-packages.gpg "$1" signed-metadata
}

# Keep each batch in the same transaction as its Containerfile install. Only the
# named arguments are fingerprinted; repo allowlists can also include dependencies.
batches=(unlock homebrew nix foot brave netbird sessions gamemode toolkit installer sway-labwc wayland-tools ffmpeg)

# shellcheck disable=SC2016
define_batch() {
    # Keep Anatase's Qt. Fedora can be ahead of it, and a package built for the newer Qt
    # (qt6ct) would upgrade only part of KDE, which broke the login screen.
    dnf_options=(-y --setopt=install_weak_deps=False '--exclude=qt6-qtbase*')
    case $1 in
        unlock)
            add_adamite_repo adamite-unlock
            packages=(adamite-unlock)
            ;;
        homebrew)
            add_repo secureblue \
                'https://download.copr.fedorainfracloud.org/results/secureblue/packages/fedora-$releasever-$basearch/' \
                secureblue-copr.gpg 'homebrew,brew-proxy*'
            packages=(homebrew brew-proxy brew-proxy-selinux)
            ;;
        nix)
            # The build sandbox's /bin/sh is busybox, only a weak dependency of nix-core.
            packages=(nix-core nix-daemon nix-legacy busybox)
            ;;
        foot)
            packages=(foot)
            ;;
        brave)
            add_repo brave 'https://brave-browser-rpm-release.s3.brave.com/$basearch' \
                brave.gpg brave-origin,brave-keyring
            packages=(brave-origin)
            ;;
        netbird)
            add_repo netbird https://pkgs.netbird.io/yum/ netbird.gpg netbird signed-metadata
            dnf_options+=(--setopt=tsflags=noscripts)
            packages=(netbird)
            ;;
        sessions)
            add_adamite_repo hyprland,hyprpm,aquamarine,hyprcursor,hyprgraphics,hyprlang,hyprutils,hyprwire,hyprtoolkit,xdg-desktop-portal-hyprland,hyprland-guiutils,adamite-keyboard,adamite-gamepad
            packages=(
                noctalia niri xwayland-satellite hyprland hyprpm xdg-desktop-portal-hyprland hyprland-guiutils
                xdg-desktop-portal-gnome # niri's screen sharing
                gtk3 python3-gobject-base # gtk-launch and the overview app catalog
                adamite-gamepad adamite-keyboard # the controller shortcuts
                python3-evdev # Gaming Mode's setup screen
            )
            ;;
        gamemode)
            # Gaming Mode: Gamescope, Steam's performance overlay, and xprop, which marks the Steam
            # setup window as Steam's so Gamescope shows it. From Valve, packaged in adamite-pkgs:
            # SteamOS Manager (TDP and performance in Steam's quick menu) and vpower (battery figures).
            # Handheld Daemon makes handheld controls one controller Steam knows. udiskie mounts SD
            # cards and drives for Steam; IBus gives Steam input methods. switcheroo-control finds the
            # discrete GPU for games.
            add_adamite_repo steamos-manager,vpower,hhd
            packages=(gamescope mangohud xprop steamos-manager vpower hhd udiskie ibus switcheroo-control)
            ;;
        greeter) # Only in the experimental image, so it isn't in the list above
            add_adamite_repo adamite-greeter
            packages=(adamite-greeter)
            ;;
        toolkit)
            add_adamite_repo adamite-toolkit,adamite-toolkit-gui
            packages=(adamite-toolkit adamite-toolkit-gui)
            ;;
        installer)
            add_adamite_repo adamite-installer
            packages=(adamite-installer)
            ;;
        sway-labwc)
            packages=(sway sway-config-minimal labwc xdg-desktop-portal-wlr)
            ;;
        wayland-tools)
            packages=(
                wl-clipboard wlr-randr kanshi wdisplays wl-mirror wtype wev
                fuzzel wofi mako dunst wlogout swaybg
                swaylock swayidle wlsunset gammastep brightnessctl playerctl swappy
            )
            # Fedora's qt6ct pulls in KDE libraries, so only where Qt apps already exist.
            if rpm -q --quiet qt6-qtbase; then packages+=(qt6ct); fi
            ;;
        ffmpeg)
            add_adamite_repo ffmpeg-full
            packages=(ffmpeg-full)
            ;;
        *) fail "unknown package batch: $1" ;;
    esac
}

query_batch() {
    local batch=$1 results package name nevra
    local -A requested=()
    define_batch "$batch"
    # A disposable cache fetches fresh metadata once per source. Keep the base's
    # enabled repositories and trust settings, but do not tolerate unavailable repos.
    results=$(dnf "${dnf_options[@]}" --quiet --setopt="system_cachedir=$probe_dir/cache" \
        --setopt='*.skip_if_unavailable=False' repoquery --available \
        --arch="$basearch,noarch" --latest-limit=1 --queryformat='%{name} %{full_nevra}\n' \
        "${packages[@]}") || fail "DNF could not query the $batch batch"

    for package in "${packages[@]}"; do
        requested[$package]=missing
    done
    while read -r name nevra; do
        if [[ -n $nevra && ${requested[$name]+requested} ]]; then
            requested[$name]=found
            printf '%s\n' "$nevra"
        fi
    done <<< "$results"
    # Repoquery can succeed even if a package is missing or matches only a provider.
    for package in "${packages[@]}"; do
        [[ ${requested[$package]} == found ]] || fail "no $basearch/noarch candidate for $package in the $batch batch"
    done
}

fingerprint() (
    export LC_ALL=C
    keys_dir=$(cd -- "$(dirname -- "$0")/../../keys" && pwd)
    # Let DNF discover release and architecture from the same base it queries.
    variables=$(dnf --dump-variables)
    releasever='' basearch=''
    while read -r name separator value; do
        [[ $separator == = ]] || continue
        case $name in
            releasever) releasever=$value ;;
            basearch) basearch=$value ;;
        esac
    done <<< "$variables"
    [[ -n $releasever && -n $basearch ]] || fail 'DNF did not identify the base release and architecture'

    probe_dir=$(mktemp -d)
    trap 'rm -rf -- "$probe_dir"' EXIT
    printf 'releasever=%s\nbasearch=%s\n' "$releasever" "$basearch" > "$probe_dir/inputs"
    for batch in "${batches[@]}"; do
        query_batch "$batch" >> "$probe_dir/inputs"
    done
    checksum=$(sort -u "$probe_dir/inputs" | sha256sum)
    printf '%s\n' "${checksum%% *}"
)

case ${1:-} in
    install)
        [[ $# == 2 ]] || fail 'usage: image-packages.sh install <batch>'
        keys_dir=/run/adamite-keys
        define_batch "$2"
        exec dnf "${dnf_options[@]}" install "${packages[@]}"
        ;;
    fingerprint)
        [[ $# == 1 ]] || fail 'usage: image-packages.sh fingerprint'
        fingerprint
        ;;
    *) fail 'usage: image-packages.sh {install <batch>|fingerprint}' ;;
esac
