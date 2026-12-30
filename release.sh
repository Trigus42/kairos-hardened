#!/usr/bin/env bash
# Publish one successful build with signed media and both immutable image refs.
# GitHub's Latest release selects it; no rolling tags move.
#
# Needs authenticated gh (GH_TOKEN), jq, python3 and sha256sum. DIST contains
# version, source-fingerprint, build-day, their -amd64/-arm64 copies,
# image-amd64.ref, image-arm64.ref, and *.iso.zst/*.raw.zst with checksums and
# signature bundles. The resulting images.json is the public discovery asset.
#
# Env:
#   SHA        release commit (default GITHUB_SHA, then git rev-parse HEAD).
#   REGISTRY   image repo (default ghcr.io/trigus42/kairos-hardened).
#   KEEP       successful build releases to retain (default 8).
#   DIST       artifact directory (default ./dist).
#   GITHUB_RUN_ID + GITHUB_RUN_ATTEMPT identify the unique CI release tag.
#              Required in CI; locally the commit, day and fingerprint identify
#              the build. SOURCE_FINGERPRINT / BUILD_DAY, if set, must match.
set -euo pipefail
cd "$(dirname "$0")"

readonly ARCHITECTURES=(amd64 arm64)
readonly METADATA_FILE=images.json
readonly MANIFEST_SCHEMA=1
readonly RELEASE_PREFIX=build
readonly DEFAULT_REGISTRY=ghcr.io/trigus42/kairos-hardened
readonly DEFAULT_KEEP=8
readonly RELEASE_LIST_LIMIT=200
readonly SHORT_SHA_LENGTH=7
readonly FINGERPRINT_PREFIX_LENGTH=12
readonly SHA256_PATTERN='^[a-f0-9]{64}$'
readonly COMMIT_SHA_PATTERN='^[a-f0-9]{40}$'
readonly VERSION_PATTERN='^v[0-9]+\.[0-9]+\.[0-9]+-k3s-v[0-9]+\.[0-9]+\.[0-9]+-k3s[0-9]+$'
readonly REPOSITORY_PATTERN='^ghcr\.io/[a-z0-9._-]+/[a-z0-9._-]+$'
readonly POSITIVE_INTEGER_PATTERN='^[1-9][0-9]*$'
readonly BUILD_TAG_PATTERN="^${RELEASE_PREFIX}-([1-9][0-9]*-[1-9][0-9]*|[a-f0-9]{${SHORT_SHA_LENGTH}}-[0-9]{8}-[a-f0-9]{${FINGERPRINT_PREFIX_LENGTH}})$"
declare -A IMAGE_REFS

fail() {
    echo "$*" >&2
    exit 1
}

validate_build_day() {
    python3 - "$DAY" <<'PYTHON' || fail 'Invalid build day'
import datetime
import sys

value = sys.argv[1]
try:
    day = datetime.date.fromisoformat(value)
except ValueError:
    sys.exit(1)
sys.exit(0 if day.isoformat() == value else 1)
PYTHON
}

load_release_inputs() {
    DIST="${DIST:-dist}"
    KEEP="${KEEP:-$DEFAULT_KEEP}"
    REGISTRY="${REGISTRY:-$DEFAULT_REGISTRY}"
    SHA="${SHA:-${GITHUB_SHA:-$(git rev-parse HEAD)}}"
    SHORT="${SHA:0:SHORT_SHA_LENGTH}"

    [[ "$KEEP" =~ $POSITIVE_INTEGER_PATTERN ]] || fail 'KEEP must be a positive integer'
    [[ "$SHA" =~ $COMMIT_SHA_PATTERN ]] || fail 'SHA must be a full commit SHA'
    [[ "$REGISTRY" =~ $REPOSITORY_PATTERN ]] || fail 'REGISTRY must be a GHCR image repository'

    VERSION="$(cat "$DIST/version")"
    FINGERPRINT="$(cat "$DIST/source-fingerprint")"
    DAY="$(cat "$DIST/build-day")"
    [[ "$VERSION" =~ $VERSION_PATTERN ]] || fail 'Invalid release version'
    [[ "$FINGERPRINT" =~ $SHA256_PATTERN ]] || fail 'Invalid source fingerprint'
    validate_build_day
    [[ "${SOURCE_FINGERPRINT:-$FINGERPRINT}" = "$FINGERPRINT" ]] || fail 'Source fingerprint differs from release inputs'
    [[ "${BUILD_DAY:-$DAY}" = "$DAY" ]] || fail 'Build day differs from release inputs'
}

validate_architecture_inputs() {
    local arch ref expected
    IMAGE_REFS=()
    for arch in "${ARCHITECTURES[@]}"; do
        [[ "$(cat "$DIST/version-$arch")" = "$VERSION" ]] || fail "Version mismatch for $arch"
        [[ "$(cat "$DIST/source-fingerprint-$arch")" = "$FINGERPRINT" ]] || fail "Source fingerprint mismatch for $arch"
        [[ "$(cat "$DIST/build-day-$arch")" = "$DAY" ]] || fail "Build day mismatch for $arch"

        ref="$(cat "$DIST/image-$arch.ref")"
        expected="$REGISTRY:$VERSION-$arch@sha256:"
        [[ "$ref" = "$expected"* && "${ref#"$expected"}" =~ $SHA256_PATTERN ]] || fail "Invalid image reference for $arch"
        IMAGE_REFS["$arch"]="$ref"
    done
}

select_release_tag() {
    if [[ "${CI:-false}" = true || "${GITHUB_ACTIONS:-false}" = true || -n "${GITHUB_RUN_ID:-}${GITHUB_RUN_ATTEMPT:-}" ]]; then
        : "${GITHUB_RUN_ID:?set GITHUB_RUN_ID for a CI release}"
        : "${GITHUB_RUN_ATTEMPT:?set GITHUB_RUN_ATTEMPT for a CI release}"
        [[ "$GITHUB_RUN_ID" =~ $POSITIVE_INTEGER_PATTERN && "$GITHUB_RUN_ATTEMPT" =~ $POSITIVE_INTEGER_PATTERN ]] || fail 'Invalid GitHub run identity'
        RELEASE_TAG="${RELEASE_PREFIX}-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
    else
        RELEASE_TAG="${RELEASE_PREFIX}-${SHORT}-${DAY//-/}-${FINGERPRINT:0:FINGERPRINT_PREFIX_LENGTH}"
    fi
}

collect_media() {
    local media
    local -a iso raw
    shopt -s nullglob
    iso=("$DIST"/*.iso.zst)
    raw=("$DIST"/*.raw.zst)
    ((${#iso[@]} > 0 && ${#raw[@]} > 0)) || fail 'Both amd64 ISO and arm64 RAW media are required'

    # Check both native builds finished compression and signing, then validate
    # the downloaded bytes before making this release discoverable.
    ASSETS=()
    for media in "${iso[@]}" "${raw[@]}"; do
        [[ -s "$media" && -s "$media.sha256" && -s "$media.sigstore.json" ]] || fail "Missing media, checksum or signature bundle: $media"
        (cd "$DIST"; sha256sum --strict -c "${media##*/}.sha256")
        ASSETS+=("$media" "$media.sha256" "$media.sigstore.json")
    done
}

write_manifest() {
    jq -n --argjson schema "$MANIFEST_SCHEMA" \
        --arg fingerprint "$FINGERPRINT" --arg day "$DAY" \
        --arg amd64 "${IMAGE_REFS[amd64]}" --arg arm64 "${IMAGE_REFS[arm64]}" '
        {
            schema: $schema,
            source_fingerprint: $fingerprint,
            build_day: $day,
            images: {amd64: $amd64, arm64: $arm64}
        }
    ' > "$DIST/$METADATA_FILE"
    ASSETS+=("$DIST/$METADATA_FILE")
}

publish() {
    local notes
    notes="$(cat <<EOF
Hardened Kairos + K3s media.

- Version: \`${VERSION}\`
- amd64 image: \`${IMAGE_REFS[amd64]}\`
- arm64 image: \`${IMAGE_REFS[arm64]}\`
- Source fingerprint: \`${FINGERPRINT}\`
- Build day (fixed CET): \`${DAY}\`
- Commit: \`${SHA}\`

The \`${METADATA_FILE}\` asset records both immutable image digests. Verify media
with the \`.sha256\` files and the cosign \`.sigstore.json\` bundles.
EOF
)"
    gh release create "$RELEASE_TAG" "${ASSETS[@]}" \
        --target "$SHA" --title "$VERSION ($DAY, $SHORT)" --notes "$notes" --latest=true
}

prune() {
    local old_releases old retained
    local query
    # Only our published, stable builds count toward retention. Keep the new
    # release even if another release has an identical publication timestamp.
    query='
        map(select(
            .isDraft == false and
            .isPrerelease == false and
            .publishedAt != null and
            (.tagName | test("'"$BUILD_TAG_PATTERN"'"))
        )) |
        sort_by(.publishedAt) | reverse | .[].tagName
    '
    old_releases="$(gh release list --limit "$RELEASE_LIST_LIMIT" \
        --json tagName,isDraft,isPrerelease,publishedAt --jq "$query")"

    echo ">> Pruning successful build releases, keeping $KEEP"
    retained=1
    while IFS= read -r old; do
        [[ -n "$old" && "$old" != "$RELEASE_TAG" ]] || continue
        if ((retained < KEEP)); then
            retained=$((retained + 1))
        else
            echo "   deleting $old"
            gh release delete "$old" --cleanup-tag --yes
        fi
    done <<< "$old_releases"
}

main() {
    load_release_inputs
    validate_architecture_inputs
    select_release_tag
    collect_media
    write_manifest
    publish
    prune
}

main "$@"
