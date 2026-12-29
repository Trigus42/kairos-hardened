#!/usr/bin/env bash
# Rebuild both native images only when source files or Alpine indexes change.
# Missing daily aliases need a first build; all other registry errors fail closed.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source-path=SCRIPTDIR source=../images.env
source ./images.env
: "${REGISTRY:?set REGISTRY=ghcr.io/owner/repository}"
repository="${REGISTRY#ghcr.io/}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Include publication/check logic too, so workflow fixes get a fresh publication.
sha256sum Dockerfile build.sh images.env release.sh scripts/*.sh .github/workflows/build.yaml > "$work/inputs"
for base in "$BASE_AMD64" "$BASE_ARM64"; do
  version="${base#*:}"
  version="${version%@*}"
  branch="${version%.*}"
  for arch in x86_64 aarch64; do
    for repo in main community; do
      url="https://dl-cdn.alpinelinux.org/alpine/v${branch}/${repo}/${arch}/APKINDEX.tar.gz"
      curl --fail --location --silent --show-error "$url" --output "$work/index"
      printf '%s %s\n' "$(sha256sum "$work/index" | cut -d ' ' -f 1)" "$url" >> "$work/inputs"
    done
  done
  # Both targets use this branch; only fetch a second branch if it differs.
  arm_version="${BASE_ARM64#*:}"
  arm_version="${arm_version%@*}"
  [[ "$branch" != "${arm_version%.*}" ]] || break
done
fingerprint="$(sha256sum "$work/inputs" | cut -d ' ' -f 1)"
token="$(curl --fail --silent --show-error \
  "https://ghcr.io/token?service=ghcr.io&scope=repository:${repository}:pull" | jq -er '.token')"
changed=false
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
  digest="$(jq -er '.config.digest | select(test("^sha256:[a-f0-9]{64}$"))' "$work/manifest")"
  curl --fail --location --silent --show-error \
    --header "Authorization: Bearer $token" \
    "https://ghcr.io/v2/${repository}/blobs/${digest}" --output "$work/config"
  previous="$(jq -r '.config.Labels["org.opencontainers.image.source-fingerprint"] // ""' "$work/config")"
  [[ "$previous" = "$fingerprint" ]] || changed=true
done
printf 'fingerprint=%s\nchanged=%s\n' "$fingerprint" "$changed" | tee -a "${GITHUB_OUTPUT:-/dev/null}"
