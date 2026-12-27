# AGENTS.md

Guidance for AI coding agents (and humans) working on **Adamite**.

## What Adamite is

Adamite is a bootable container image (bootc) built from a `Containerfile`.
It began as a fork of the [Anatase](https://anatase.org) image template
(`github.com/anatase-org/template`). Since 2026-12-15 (2b83c9e) it starts
`FROM` Fedora's `fedora-bootc`, with niri and Noctalia and no KDE. Anatase-based
systems can't `bootc switch` to it; it installs fresh from the ISO.

The `examples/` Containerfiles still start `FROM` Anatase (`i.anatase.org/...`).

## Artwork and copyright

The published image must contain no Anatase artwork. Anatase's logos are under
a [restrictive license](https://github.com/anatase-org/anatase/blob/master/cards/base/identity/COPYING).

- All artwork Adamite ships is its own: the bipyramid in `logo/`, `res/branding/`
  and `files/branding/`. Some files keep Anatase's file names only so they
  replace Anatase's files in the KDE examples; their content is Adamite's.
- Never copy artwork, wallpapers or logos from Anatase, or from any image or repo
  whose license doesn't allow redistribution. Fedora's packaged backgrounds are fine.
- Never publish an image built `FROM` Anatase (including the examples) to GHCR:
  it would carry Anatase's artwork in its base layers.
- On 2026-12-21 every `ghcr.io/lutvzn/adamite` version built on Anatase was
  deleted (18 images from 2026-11-26 to 2026-12-15, plus their signatures). Those
  images can be recognized by the inherited `org.opencontainers.image.title: Anatase` label.

## Repository layout

| Path | Purpose |
|------|---------|
| `Containerfile` | The Adamite image definition. |
| `examples/` | Alternative desktop Containerfiles (GNOME, Cosmic, Cinnamon, XFCE, Niri). |
| `files/nix/` | `adamite-nix-gpu`, which gives Nix-installed GUI apps the image's GPU drivers, with its boot timer and service. |
| `files/nap/` | The root half of `adamite nap` (in adamite-toolkit): a service that lets USB keyboards and mice sleep, and the polkit rule to start it. |
| `update.sh` | Local build + `bootc switch` to the built image. Runs as root and changes the running system. |
| `.github/workflows/build.yml` | CI build and push to GHCR. Only rebuilds when the Anatase version or the commit changes. |
| `readme.md` | User-facing docs. |
| `documentation/` | Testing guide (`TESTING.md`), research notes (`notes/`) and task write-ups (`tasks/`). |

## Core goals

Every change should serve these three goals, in this order of priority when they conflict:

### 1. Security
- Only install packages from Fedora repos or the repos Anatase already ships. Treat every new COPR, third-party repo, or `curl | sh` as a risk: justify it, pin it where possible, and point it out to the user.
- Never weaken system defaults: SELinux stays enforcing, the firewall stays on, and no broad `chmod`/`chown` on system paths. Don't disable signature checks (`gpgcheck=0`, `--nogpgcheck`, `--no-verify`).
- Don't bake secrets, tokens, keys, or user-specific data into the image. Everything in the image is public once it's pushed to GHCR.
- CI: keep `permissions:` minimal, pass secrets through `env:` rather than inlining them in commands, and prefer pinned actions.
- Prefer services that are off by default. Only `systemctl enable` what the image actually needs. Exception: `adamite-nix-gpu.timer` is on by default so Nix apps get GPU drivers without a manual step. It exits at once unless Nix has installed something and its drivers don't match the image.

### 2. Performance
- Keep the image small: use `--setopt=install_weak_deps=False`, avoid pulling in whole groups when a few packages will do, and don't add packages that duplicate something Anatase already provides.
- Keep layers few and the cache useful. Group related `dnf install` calls, and put things that change often late in the file.
- Don't add background daemons, timers, or polling services unless they're necessary.
- Keep the CI "skip if unchanged" logic (version/commit labels) working so builds don't run when nothing changed.

### 3. Simplicity
- Prefer a short, readable `Containerfile` over clever scripting. One clear purpose per `RUN` block, with a comment explaining *why*.
- Don't add build systems, frameworks, or extra tooling when a plain shell line will do.
- Keep the template's structure, so anyone familiar with Anatase can read Adamite at a glance.
- Remove dead code and stale comments rather than piling on more.

## Upstream compatibility (important)

The main image is no longer `bootc switch`-compatible with Anatase (see above).
The rules below still apply to the `examples/`, and keep upstream template
changes easy to merge.

**Do not change these without explicitly warning the user first:**

- The `FROM` image or tag (e.g. switching `stable` to `rolling`, or moving off `i.anatase.org`).
- The final cleanup step (`rm -rf /var && mkdir -p /var/tmp`). It must stay the last step, because bootc relies on it.
- Removing or replacing packages, services, or config that Anatase ships (KDE, kwallet, Handheld Daemon, gamemode, Nvidia drivers, the updater, etc.).
- Changes to `/etc` defaults, `/usr/lib` systemd units, PAM, the bootloader, kernel args, or the kernel, because they can break rebasing back to upstream.
- Changing the secret manager (kwallet vs. oo7), since users lose stored secrets when switching.
- Changes to the CI image labels (`org.anatase.version`, `org.opencontainers.image.*`) or the version/commit skip logic.
- Restructuring files that upstream also has (`Containerfile`, `update.sh`, `build.yml`, `readme.md`) in ways that make future upstream merges painful.

**How to warn:** before making the change, state clearly:

> ⚠️ **Upstream compatibility:** _what_ changes, _why_ it may break compatibility
> with Anatase (rebasing, updates, or upstream merges), and a safer alternative if one exists.

Then wait for the user to confirm. If unsure whether something affects compatibility, assume it does and warn.

## Working rules for agents

- **Never run `update.sh`** or `bootc switch`/`bootc update` on your own. They modify the host system and need root. Tell the user the command instead. Never run it inside a Space/container either.
- **Ask before starting a CI build** (`gh workflow run build.yml` or re-running a run), unless the task is fixing CI itself. A green build signs and publishes `ghcr.io/<owner>/adamite:latest`, so it's a release, not just a test.
- **CI builds run only from the default branch (`main`)**, even when dispatched by hand. Merge the change first, then dispatch `build.yml`.
- To check a change without deploying it, a plain build is enough:
  `podman build --pull=always -f Containerfile -t localhost/adamite-test .`
- [documentation/TESTING.md](./documentation/TESTING.md) describes the CI checks, how to debug a failed run, and the manual tests. Update it when you add or change a check.
- Keep examples self-contained and consistent with each other (same cleanup step, same `install_weak_deps=False` style).
- Keep docs in sync. If behavior changes, update `readme.md` in the same change.
- Keep commits small and focused, with messages in the imperative mood (matching the existing history).
