#!/usr/bin/env bash
# Check source changes, daily package gating and fail-closed registry behavior.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/repo/scripts" "$work/repo/.github/workflows"
cp "$root/scripts/"*.sh "$root/scripts/"*.py "$work/repo/scripts/"
cp "$root/Dockerfile" "$root/build.sh" "$root/images.env" "$root/release.sh" "$work/repo/"
cp "$root/.github/workflows/build.yaml" "$work/repo/.github/workflows/"
cat > "$work/repo/scripts/package-updates.sh" <<'PACKAGES'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$3" >> "$PACKAGE_CALLS"
[[ "${PACKAGE_ERROR:-false}" != true ]] || exit 1
if [[ "${PACKAGE_ARCH:-}" = "$3" ]]; then echo true; else echo false; fi
PACKAGES
cat > "$work/curl.sh" <<'CURL'
curl() {
local out= url= status=200 body arch
while [ "$#" -gt 0 ]; do
  case "$1" in
    --output) out="$2"; shift 2 ;;
    --header|--write-out) shift 2 ;;
    --*) shift ;;
    *) url="$1"; shift ;;
  esac
done
case "$url" in
  */token\?*)
    [[ "${TOKEN_ERROR:-false}" != true ]] || exit 22
    body='{"token":"test-token"}'
    ;;
  */manifests/daily-*)
    arch="${url##*daily-}"
    status="${MANIFEST_STATUS:-200}"
    [[ "${MISSING_ARCH:-}" != "$arch" ]] || status=404
    body="$(printf '{"config":{"digest":"sha256:%064d"}}' 1)"
    ;;
  */blobs/*)
    [[ "${BLOB_ERROR:-false}" != true ]] || exit 22
    body="$(jq -n --arg fingerprint "${PREVIOUS:-}" --arg day "${PREVIOUS_DAY:-}" '{config:{Labels:{"org.opencontainers.image.source-fingerprint":$fingerprint,"org.opencontainers.image.build-day":$day}}}')"
    ;;
  *) echo "Unexpected URL: $url" >&2; exit 1 ;;
esac
if [ -n "$out" ]; then printf '%s\n' "$body" > "$out"; else printf '%s\n' "$body"; fi
[[ "$url" != */manifests/* ]] || printf '%s' "$status"
}
CURL
# shellcheck source=/dev/null
source "$work/curl.sh"
export -f curl
export REGISTRY=ghcr.io/example/image GITHUB_OUTPUT="$work/output" PACKAGE_CALLS="$work/packages"
export GITHUB_EVENT_NAME=schedule
run_check() {
  : > "$GITHUB_OUTPUT"; : > "$PACKAGE_CALLS"
  bash "$work/repo/scripts/check-inputs.sh" > "$work/log" 2>&1
}
run_check
grep -qx 'changed=true' "$GITHUB_OUTPUT"
test ! -s "$PACKAGE_CALLS"
export PREVIOUS
PREVIOUS="$(sed -n 's/^fingerprint=//p' "$GITHUB_OUTPUT")"
run_check
grep -qx 'changed=false' "$GITHUB_OUTPUT"
[[ "$(cat "$PACKAGE_CALLS")" = $'amd64\narm64' ]]

# A relevant package change on either arch builds both images.
for arch in amd64 arm64; do
  PACKAGE_ARCH="$arch" run_check
  grep -qx 'changed=true' "$GITHUB_OUTPUT"
  MISSING_ARCH="$arch" run_check
  grep -qx 'changed=true' "$GITHUB_OUTPUT"
done

# Successful publication today makes fallbacks no-ops despite newer packages.
export PREVIOUS_DAY
PREVIOUS_DAY="$(TZ=Etc/GMT-1 date +%F)"
PACKAGE_ARCH=amd64 run_check
grep -qx 'changed=false' "$GITHUB_OUTPUT"
test ! -s "$PACKAGE_CALLS"
# Missing peer publication still retries; source changes and PRs stay independent.
MISSING_ARCH=arm64 run_check
grep -qx 'changed=true' "$GITHUB_OUTPUT"
GITHUB_EVENT_NAME=pull_request PACKAGE_ARCH=arm64 run_check
grep -qx 'changed=true' "$GITHUB_OUTPUT"
printf '\n# changed build input\n' >> "$work/repo/Dockerfile"
run_check
grep -qx 'changed=true' "$GITHUB_OUTPUT"
cp "$root/Dockerfile" "$work/repo/Dockerfile"
PREVIOUS_DAY=2026-01-01 PACKAGE_ARCH=arm64 run_check
grep -qx 'changed=true' "$GITHUB_OUTPUT"

# Failures never masquerade as successful no-change or rebuild decisions.
for status in 401 403 429 500; do
  if MANIFEST_STATUS="$status" run_check; then echo "Accepted HTTP $status" >&2; exit 1; fi
  test ! -s "$GITHUB_OUTPUT"
done
for error in TOKEN_ERROR BLOB_ERROR PACKAGE_ERROR; do
  export "$error=true"
  if PREVIOUS_DAY=2026-01-01 run_check; then echo "Accepted $error" >&2; exit 1; fi
  test ! -s "$GITHUB_OUTPUT"
  unset "$error"
done
printf 'Package-aware daily build gating tests passed\n'
