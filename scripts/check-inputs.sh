#!/usr/bin/env bash
# Source changes build immediately; scheduled package refreshes publish once/day.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source-path=SCRIPTDIR source=../images.env
source ./images.env
: "${REGISTRY:?set REGISTRY=ghcr.io/owner/repository}"
repository="${REGISTRY#ghcr.io/}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Repository indexes are deliberately excluded: only installed packages matter.
fingerprint="$(sha256sum Dockerfile build.sh images.env release.sh scripts/*.sh scripts/*.py .github/workflows/build.yaml | sha256sum | cut -d ' ' -f 1)"
build_day="$(TZ=Etc/GMT-1 date +%F)"
token="$(curl --fail --silent --show-error \
  "https://ghcr.io/token?service=ghcr.io&scope=repository:${repository}:pull" | jq -er '.token')"
changed=false
published_today=true
declare -A images
for arch in amd64 arm64; do
  status="$(curl --silent --show-error \
    --header "Authorization: Bearer $token" \
    --header 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
    --output "$work/manifest" --write-out '%{http_code}' \
    "https://ghcr.io/v2/${repository}/manifests/daily-${arch}")"
  case "$status" in
    404) changed=true; continue ;;
    200) ;;
    *) echo "Registry manifest request for daily-${arch} failed: HTTP $status" >&2; exit 1 ;;
  esac
  images[$arch]="$REGISTRY@sha256:$(sha256sum "$work/manifest" | cut -d ' ' -f 1)"
  digest="$(jq -er '.config.digest | select(test("^sha256:[a-f0-9]{64}$"))' "$work/manifest")"
  curl --fail --location --silent --show-error \
    --header "Authorization: Bearer $token" \
    "https://ghcr.io/v2/${repository}/blobs/${digest}" --output "$work/config"
  previous="$(jq -r '.config.Labels["org.opencontainers.image.source-fingerprint"] // ""' "$work/config")"
  [[ "$previous" = "$fingerprint" ]] || changed=true
  previous_day="$(jq -r '.config.Labels["org.opencontainers.image.build-day"] // ""' "$work/config")"
  [[ "$previous_day" = "$build_day" ]] || published_today=false
done
if [[ "$changed" = false && ( "${GITHUB_EVENT_NAME:-}" != schedule || "$published_today" = false ) ]]; then
  for arch in amd64 arm64; do
    result="$(bash scripts/package-updates.sh "${images[$arch]}" "$BASE_AMD64" "$arch")"
    case "$result" in
      true) changed=true ;;
      false) ;;
      *) echo "Invalid package solver result for $arch" >&2; exit 1 ;;
    esac
  done
fi
printf 'fingerprint=%s\nchanged=%s\nbuild-day=%s\n' "$fingerprint" "$changed" "$build_day" | tee -a "${GITHUB_OUTPUT:-/dev/null}"
