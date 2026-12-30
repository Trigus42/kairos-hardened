#!/usr/bin/env bash
# Check source/package changes against complete releases, never discovery aliases.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/repo/scripts/gvisor-config" "$work/repo/.github/workflows"
cp "$root/scripts/"*.sh "$root/scripts/"*.py "$root/scripts/"*.openrc "$work/repo/scripts/"
cp "$root/scripts/gvisor-config/"* "$work/repo/scripts/gvisor-config/"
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
local out= url= body authenticated=false
while [ "$#" -gt 0 ]; do
  case "$1" in
    --config)
      [[ "$2" = - ]] || return 1
      IFS= read -r credential
      [[ "$credential" = 'header = "Authorization: Bearer fixture-token"' ]] || return 1
      authenticated=true
      shift 2 ;;
    --output) out="$2"; shift 2 ;;
    --*) shift ;;
    *) url="$1"; shift ;;
  esac
done
case "$url" in
  */releases/latest)
    [[ "${REQUIRE_AUTH:-false}" != true || "$authenticated" = true ]] || return 22
    [[ "${RELEASE_ERROR:-false}" != true ]] || exit 22
    body='{"draft":false,"prerelease":false,"assets":[{"name":"images.json","browser_download_url":"https://github.com/Example/image/releases/download/build-1/images.json"}]}'
    [[ "${MISSING_ASSET:-false}" != true ]] || body='{"draft":false,"prerelease":false,"assets":[]}'
    ;;
  https://github.com/Example/image/releases/download/build-1/images.json)
    [[ "$authenticated" = false ]] || return 1
    [[ "${METADATA_ERROR:-false}" != true ]] || exit 22
    body="$(jq -n --arg fingerprint "$PREVIOUS" --arg day "${PREVIOUS_DAY:-2026-01-01}" '{schema:1,source_fingerprint:$fingerprint,build_day:$day,images:{amd64:("ghcr.io/example/image:v4.9.3-k3s-v1.37.4-k3s1-amd64@sha256:"+("a"*64)),arm64:("ghcr.io/example/image:v4.9.3-k3s-v1.37.4-k3s1-arm64@sha256:"+("b"*64))}}')"
    [[ "${MISSING_ARCH:-false}" != true ]] || body="$(jq 'del(.images.arm64)' <<< "$body")"
    ;;
  *) echo "Unexpected URL (including forbidden alias): $url" >&2; exit 1 ;;
esac
printf '%s\n' "$body" > "$out"
}
CURL
# shellcheck source=/dev/null
source "$work/curl.sh"
export -f curl
export REGISTRY=ghcr.io/example/image GITHUB_OUTPUT="$work/output" PACKAGE_CALLS="$work/packages" GITHUB_EVENT_NAME=schedule
export PREVIOUS
PREVIOUS=$(printf '%064d' 0)
run_check() {
  : > "$GITHUB_OUTPUT"; : > "$PACKAGE_CALLS"
  bash "$work/repo/scripts/check-inputs.sh" > "$work/log" 2>&1
}
run_check
grep -qx 'changed=true' "$GITHUB_OUTPUT"
test ! -s "$PACKAGE_CALLS"
GH_TOKEN=fixture-token REQUIRE_AUTH=true run_check
grep -qx 'changed=true' "$GITHUB_OUTPUT"
if grep -Fq fixture-token "$work/log"; then
  echo 'Source discovery exposed its credential' >&2
  exit 1
fi
PREVIOUS="$(sed -n 's/^fingerprint=//p' "$GITHUB_OUTPUT")"
run_check
grep -qx 'changed=false' "$GITHUB_OUTPUT"
[[ "$(cat "$PACKAGE_CALLS")" = $'amd64\narm64' ]]
for arch in amd64 arm64; do
  PACKAGE_ARCH="$arch" run_check
  grep -qx 'changed=true' "$GITHUB_OUTPUT"
done
export PREVIOUS_DAY
PREVIOUS_DAY="$(TZ=Etc/GMT-1 date +%F)"
PACKAGE_ARCH=amd64 run_check
grep -qx 'changed=false' "$GITHUB_OUTPUT"
test ! -s "$PACKAGE_CALLS"
GITHUB_EVENT_NAME=pull_request PACKAGE_ARCH=arm64 run_check
grep -qx 'changed=true' "$GITHUB_OUTPUT"
printf '\n# changed build input\n' >> "$work/repo/Dockerfile"
run_check
grep -qx 'changed=true' "$GITHUB_OUTPUT"
cp "$root/Dockerfile" "$work/repo/Dockerfile"
# Every baked runtime/config input participates in change detection.
for input in scripts/install-gvisor.sh scripts/gvisor.openrc scripts/gvisor-config/config-v3.toml.tmpl scripts/gvisor-config/runsc.toml; do
  printf '\n# changed gVisor input\n' >> "$work/repo/$input"
  run_check
  grep -qx 'changed=true' "$GITHUB_OUTPUT"
  cp "$root/$input" "$work/repo/$input"
done
PREVIOUS_DAY=2026-01-01 PACKAGE_ARCH=arm64 run_check
grep -qx 'changed=true' "$GITHUB_OUTPUT"
# Missing discovery state fails closed; it never triggers a rebuild.
for error in RELEASE_ERROR METADATA_ERROR MISSING_ASSET MISSING_ARCH PACKAGE_ERROR; do
  export "$error=true"
  if PREVIOUS_DAY=2026-01-01 run_check; then echo "Accepted $error" >&2; exit 1; fi
  test ! -s "$GITHUB_OUTPUT"
  test "$error" = PACKAGE_ERROR || test ! -s "$PACKAGE_CALLS"
  unset "$error"
done
printf 'Alias-free package-aware daily gating tests passed\n'
