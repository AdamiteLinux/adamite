#!/usr/bin/env bash
set -euo pipefail

: "${SIGNING_KEY:?set this repository secret; see the README}"
: "${SIGNING_PASSPHRASE:?set this repository secret; see the README}"

umask 077
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf '%s\n' "$SIGNING_KEY" > "$tmp/key"
printf '%s' "$SIGNING_PASSPHRASE" > "$tmp/passphrase"
if ! COSIGN_PASSWORD="$SIGNING_PASSPHRASE" cosign public-key --key "$tmp/key" > "$tmp/adamite-image.pub"; then
    echo 'SIGNING_PASSPHRASE does not decrypt SIGNING_KEY. Set both secrets again; see the README.' >&2
    exit 1
fi
unset SIGNING_KEY SIGNING_PASSPHRASE

repo=${IMAGE%:*}
candidate="$repo:candidate"
mirror=i.adamite.org/adamite
key_release=image-signing-key
# While installed systems move to the org's package, every build goes to both.
org=
if [[ $repo == ghcr.io/lutvzn/adamite && ${GITHUB_REPOSITORY_OWNER,,} == adamitelinux ]]; then
    org=ghcr.io/adamitelinux/adamite
fi
org_image=$org:${IMAGE##*:}
mkdir "$tmp/registries.d"
{
    printf 'docker:\n  %s:\n    use-sigstore-attachments: true\n' "$repo"
    if [[ $repo == ghcr.io/lutvzn/adamite ]]; then
        printf '  %s:\n    use-sigstore-attachments: true\n' "$mirror"
    fi
    if [[ $org ]]; then
        printf '  %s:\n    use-sigstore-attachments: true\n' "$org"
    fi
} > "$tmp/registries.d/adamite.yaml"

# One public trust anchor. Refuse a changed key instead of silently rotating it.
if gh release view "$key_release" > /dev/null 2> "$tmp/release-error"; then
    gh release download "$key_release" --pattern adamite-image.pub --output "$tmp/published.pub"
    if ! cmp -s "$tmp/adamite-image.pub" "$tmp/published.pub"; then
        echo 'The signing key does not match the published verification key.' >&2
        exit 1
    fi
elif ! grep -q 'release not found' "$tmp/release-error"; then
    cat "$tmp/release-error" >&2
    exit 1
fi
if [[ ${1-} == --check-key ]]; then
    echo 'The signing key decrypts and matches the published verification key, if any.'
    exit 0
fi

# Sign for the final tag, but only upload the candidate. Its digest is the one
# used for verification and promotion, so a moved candidate tag cannot race us.
sudo skopeo --registries.d "$tmp/registries.d" copy --authfile "$REGISTRY_AUTH_FILE" \
    --sign-by-sigstore-private-key "$tmp/key" --sign-passphrase-file "$tmp/passphrase" \
    --sign-identity "$IMAGE" --digestfile "$tmp/digest" \
    "containers-storage:$IMAGE" "docker://$candidate"
digest=$(< "$tmp/digest")
[[ $digest =~ ^sha256:[0-9a-f]{64}$ ]]
# Copy the pushed manifest so the digest matches, signed for the org's own name.
if [[ $org ]]; then
    sudo skopeo --registries.d "$tmp/registries.d" copy --authfile "$REGISTRY_AUTH_FILE" \
        --preserve-digests --remove-signatures \
        --sign-by-sigstore-private-key "$tmp/key" --sign-passphrase-file "$tmp/passphrase" \
        --sign-identity "$org_image" "docker://$repo@$digest" "docker://$org:candidate"
fi
rm "$tmp/key" "$tmp/passphrase"

jq -n --arg repo "$repo" --arg mirror "$mirror" --arg tag "$IMAGE" \
    --arg org "$org" --arg org_tag "$org_image" --arg key "$tmp/adamite-image.pub" '
    def sign($ref): [{type: "sigstoreSigned", keyPath: $key,
      signedIdentity: {type: "exactReference", dockerReference: $ref}}];
    {default: [{type: "reject"}], transports: {docker: ({($repo): sign($tag), ($mirror): sign($tag)}
      + if $org == "" then {} else {($org): sign($org_tag)} end)}}
' > "$tmp/policy.json"
verified_copy() {
    skopeo --policy "$tmp/policy.json" --registries.d "$tmp/registries.d" copy \
        --authfile "$REGISTRY_AUTH_FILE" --preserve-digests --remove-signatures \
        "docker://$1" "docker://$2"
}

# Verify before exposing a public key or promoting the image. Both tags point
# into the same GHCR repository; the digest's signature stays there in place.
verified_copy "$repo@$digest" "$candidate"
if [[ $org ]]; then
    verified_copy "$org@$digest" "$org:candidate"
fi
if [[ ! -f $tmp/published.pub ]]; then
    gh release create "$key_release" "$tmp/adamite-image.pub" "$CANDIDATE_OUTPUT/niri.png" \
        --target "$GITHUB_SHA" --prerelease --title 'Image signature verification' \
        --notes 'Adamite image verification key and a niri screenshot from the first validated release. See the README for installation instructions.'
fi
# The old address goes last: the next run only checks it, so a failure before it gets retried.
if [[ $org ]]; then
    verified_copy "$org@$digest" "$org_image"
fi
verified_copy "$repo@$digest" "$IMAGE"

# The vanity registry is a read-only front. Try the same cryptographic check
# through it; a proxy outage must not block security updates via GHCR.
if [[ $repo == ghcr.io/lutvzn/adamite ]] && ! verified_copy "$mirror@$digest" "$candidate"; then
    echo '::warning::Signature verification through i.adamite.org failed; use GHCR for verified installs.'
fi
