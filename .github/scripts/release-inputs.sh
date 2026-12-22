#!/usr/bin/env bash
set -euo pipefail

base=$(awk 'toupper($1) == "FROM" { base = $2 } END { print base }' Containerfile)
# skopeo can't read tag@digest, so drop the tag; the digest is what pins it.
base=$(sed -E 's|:[^/@]*@|@|' <<< "$base")
metadata=$(skopeo inspect --no-tags "docker://$base")
version=$(jq -er '.Labels["org.opencontainers.image.version"] | strings | select(test("^[A-Za-z0-9._+-]+$"))' <<< "$metadata")
digest=$(jq -er '.Digest | strings | select(test("^sha256:[0-9a-f]{64}$"))' <<< "$metadata")
repository=$(jq -er '.Name | strings | select(length > 0)' <<< "$metadata")
pinned_base="$repository@$digest"
owner=${GITHUB_REPOSITORY_OWNER,,}
# Installed systems update from ghcr.io/lutvzn, so the org keeps publishing there. Forks use their own.
[[ $owner != adamitelinux ]] || owner=lutvzn
image="ghcr.io/$owner/${IMAGE_NAME}:latest"

# An unpublished tag is normal on the first run. Don't swallow network errors.
inspect_error=$(mktemp)
trap 'rm -f "$inspect_error"' EXIT
if ! published=$(skopeo inspect --no-tags "docker://$image" 2> "$inspect_error"); then
    if grep -Eq 'manifest unknown|name unknown' "$inspect_error"; then
        published='{}'
    else
        cat "$inspect_error" >&2
        exit 1
    fi
fi

# Probe the same base, DNF configuration and RPM lists used by the actual build.
sudo podman pull "$pinned_base" >&2
rpm_inputs=$(sudo podman run --rm --pull=never --volume "$PWD:/src:ro" \
    --workdir /src --entrypoint /bin/bash "$pinned_base" "$PROBE" fingerprint)
[[ $rpm_inputs =~ ^[0-9a-f]{64}$ ]]

if jq -e --arg version "$version" --arg revision "$GITHUB_SHA" \
    --arg digest "$digest" --arg rpms "$rpm_inputs" '
    .Labels as $l | $l["org.anatase.version"] == $version and
        $l["org.opencontainers.image.revision"] == $revision and
        $l["org.adamite.base.digest"] == $digest and
        $l["org.adamite.rpm.inputs"] == $rpms
' <<< "$published" > /dev/null; then
    echo 'Release inputs unchanged; skipping build.'
    echo 'changed=false' >> "$GITHUB_OUTPUT"
else
    {
        echo "IMAGE=$image"
        echo "BASE_IMAGE=$pinned_base"
        echo "ANATASE_VERSION=$version"
        echo "RPM_INPUTS=$rpm_inputs"
    } >> "$GITHUB_ENV"
    echo 'changed=true' >> "$GITHUB_OUTPUT"
fi
