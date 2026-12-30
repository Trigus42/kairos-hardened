#!/usr/bin/env bash
# Rebuild changed sources, or relevant installed packages once per CET day.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source-path=SCRIPTDIR source=../images.env
source ./images.env

readonly RELEASE_METADATA_NAME=images.json
readonly BUILD_TIME_ZONE=Etc/GMT-1
readonly -a ARCHITECTURES=(amd64 arm64)
: "${REGISTRY:?set REGISTRY=ghcr.io/owner/repository}"
repository="${REGISTRY#ghcr.io/}"
[[ "$repository" != "$REGISTRY" ]] || { echo 'Expected GHCR image repository' >&2; exit 1; }
readonly RELEASE_API="https://api.github.com/repos/$repository/releases/latest"
readonly RELEASE_DOWNLOAD_PREFIX="https://github.com/$repository/releases/download/"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

source_fingerprint() {
    # Repository indexes are excluded: only the resolved installed set matters.
    sha256sum Dockerfile build.sh images.env release.sh scripts/*.sh scripts/*.py \
        scripts/*.openrc scripts/gvisor-config/* .github/workflows/build.yaml \
        | sha256sum | cut -d ' ' -f 1
}

fetch_release_metadata() {
    local metadata_url
    if [[ -n "${GH_TOKEN:-}" ]]; then
        # Keep the credential off argv and restrict it to the fixed GitHub API.
        printf 'header = "Authorization: Bearer %s"\n' "$GH_TOKEN" |
            curl --config - --fail --silent --show-error "$RELEASE_API" --output "$work/release.json"
    else
        curl --fail --silent --show-error "$RELEASE_API" --output "$work/release.json"
    fi
    metadata_url="$(jq -er \
        --arg name "$RELEASE_METADATA_NAME" \
        --arg prefix "$RELEASE_DOWNLOAD_PREFIX" '
        select(.draft == false and .prerelease == false)
        | [.assets[] | select(.name == $name) | .browser_download_url]
        | select(length == 1) | .[0]
        | select((ascii_downcase | startswith($prefix)) and endswith("/" + $name))
    ' "$work/release.json")"
    curl --fail --location --silent --show-error "$metadata_url" --output "$work/$RELEASE_METADATA_NAME"
}

validate_release_metadata() {
    local version_pattern='v[0-9]+\.[0-9]+\.[0-9]+-k3s-v[0-9]+\.[0-9]+\.[0-9]+-k3s[0-9]+'
    local digest_pattern='sha256:[a-f0-9]{64}'
    jq -e --arg repository "$REGISTRY" --arg version "$version_pattern" --arg digest "$digest_pattern" '
        .schema == 1
        and (.source_fingerprint | test("^[a-f0-9]{64}$"))
        and (.build_day | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$"))
        and (.images | keys == ["amd64", "arm64"])
        and all(.images | to_entries[];
            . as $image
            | (.value | startswith($repository + ":"))
            and (.value | test("^ghcr\\.io/[a-z0-9._/-]+:" + $version + "-" + $image.key + "@" + $digest + "$"))
        )
    ' "$work/$RELEASE_METADATA_NAME" >/dev/null
}

packages_changed() {
    local architecture image result
    local changed=false
    for architecture in "${ARCHITECTURES[@]}"; do
        image="$(jq -r --arg architecture "$architecture" '.images[$architecture]' "$work/$RELEASE_METADATA_NAME")"
        result="$(bash scripts/package-updates.sh "$image" "$BASE_AMD64" "$architecture")"
        case "$result" in
            true) changed=true ;;
            false) ;;
            *) echo "Invalid package solver result for $architecture" >&2; return 1 ;;
        esac
    done
    printf '%s\n' "$changed"
}

main() {
    local fingerprint build_day previous_source previous_day changed=false
    fingerprint="$(source_fingerprint)"
    build_day="$(TZ="$BUILD_TIME_ZONE" date +%F)"
    fetch_release_metadata
    validate_release_metadata
    previous_source="$(jq -r '.source_fingerprint' "$work/$RELEASE_METADATA_NAME")"
    previous_day="$(jq -r '.build_day' "$work/$RELEASE_METADATA_NAME")"

    if [[ "$previous_source" != "$fingerprint" ]]; then
        changed=true
    elif [[ "${GITHUB_EVENT_NAME:-}" = schedule && "$previous_day" = "$build_day" ]]; then
        # A successful complete publication today makes package-only fallbacks no-ops.
        changed=false
    else
        changed="$(packages_changed)"
    fi
    printf 'fingerprint=%s\nchanged=%s\nbuild-day=%s\n' \
        "$fingerprint" "$changed" "$build_day" | tee -a "${GITHUB_OUTPUT:-/dev/null}"
}

main
