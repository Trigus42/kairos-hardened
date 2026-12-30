#!/usr/bin/env bash
# Exercise published release assets and failure boundaries without GitHub.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cp "$root/release.sh" "$work/"
mkdir "$work/bin"
cat > "$work/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$1 $2 ${3:-}" >> "$CALLS"
[[ "$1" = release ]] || exit 1
operation="$2"
shift 2
case "$operation" in
  create)
    [[ "${FAIL_CREATE:-false}" != true ]] || exit 1
    tag="$1"
    shift
    mkdir "$PUBLISHED/$tag"
    while (($#)); do
      case "$1" in
        --latest=true) printf 'true\n' > "$PUBLISHED/$tag/latest"; shift ;;
        --target|--title|--notes)
          printf '%s\n' "$2" > "$PUBLISHED/$tag/${1#--}"
          shift 2 ;;
        --*) echo "Unexpected release flag $1" >&2; exit 1 ;;
        *) cp "$1" "$PUBLISHED/$tag/"; shift ;;
      esac
    done
    ;;
  list)
    while [[ "$1" != --jq ]]; do shift; done
    jq -r "$2" "$RELEASES"
    ;;
  delete) ;;
  *) exit 1 ;;
esac
GH
chmod +x "$work/bin/gh"
export PATH="$work/bin:$PATH" CALLS="$work/calls" PUBLISHED="$work/published" RELEASES="$work/releases.json"
SHA="$(printf 'a%.0s' {1..40})"
export SHA REGISTRY=ghcr.io/trigus42/kairos-hardened
export GITHUB_ACTIONS=true CI=false GITHUB_RUN_ID=42 GITHUB_RUN_ATTEMPT=2
unset SOURCE_FINGERPRINT BUILD_DAY FAIL_CREATE
version=v4.9.3-k3s-v1.37.4-k3s1
fingerprint="$(printf 'b%.0s' {1..64})"
amd64="$REGISTRY:$version-amd64@sha256:$(printf 'c%.0s' {1..64})"
arm64="$REGISTRY:$version-arm64@sha256:$(printf 'd%.0s' {1..64})"

prepare() {
  rm -rf "$work/dist" "$PUBLISHED"
  mkdir "$work/dist" "$PUBLISHED"
  : > "$CALLS"
  printf '[]\n' > "$RELEASES"
  printf '%s\n' "$version" > "$work/dist/version"
  printf '%s\n' "$fingerprint" > "$work/dist/source-fingerprint"
  printf '2026-12-30\n' > "$work/dist/build-day"
  for arch in amd64 arm64; do
    for metadata in version source-fingerprint build-day; do
      cp "$work/dist/$metadata" "$work/dist/$metadata-$arch"
    done
  done
  printf '%s\n' "$amd64" > "$work/dist/image-amd64.ref"
  printf '%s\n' "$arm64" > "$work/dist/image-arm64.ref"
  for media in kairos-amd64.iso.zst kairos-arm64.raw.zst; do
    printf 'compressed test media %s\n' "$media" > "$work/dist/$media"
    (cd "$work/dist"; sha256sum "$media" > "$media.sha256")
    printf '{"bundle":"signed media"}\n' > "$work/dist/$media.sigstore.json"
  done
}

assert_rejected() {
  if bash "$work/release.sh" > "$work/log" 2>&1; then
    echo "Accepted invalid release: $1" >&2
    exit 1
  fi
  if [[ -s "$CALLS" ]]; then
    echo "Touched GitHub for invalid release: $1" >&2
    exit 1
  fi
}

prepare
# Legacy tags and unsuccessful releases must not affect retention or get deleted.
jq -n '[range(1; 13) | {tagName: ("build-" + tostring + "-1"), isDraft: false, isPrerelease: false, publishedAt: ("2026-12-30T00:00:" + (if . < 10 then "0" else "" end) + tostring + "Z")}] +
  [{tagName: "build-42-2", isDraft: false, isPrerelease: false, publishedAt: "2026-12-30T00:00:30Z"},
   {tagName: "latest", isDraft: false, isPrerelease: false, publishedAt: "2026-12-30T00:00:31Z"},
   {tagName: "v4.9.3-k3s-v1.37.4-k3s1", isDraft: false, isPrerelease: false, publishedAt: "2026-12-30T00:00:31Z"},
   {tagName: "build-99-1", isDraft: true, isPrerelease: false, publishedAt: null},
   {tagName: "build-98-1", isDraft: false, isPrerelease: true, publishedAt: "2026-12-30T00:00:31Z"},
   {tagName: "build-unrelated", isDraft: false, isPrerelease: false, publishedAt: "2026-12-30T00:00:31Z"}]' > "$RELEASES"
bash "$work/release.sh" > "$work/log" 2>&1
published="$PUBLISHED/build-42-2"
jq -e --arg fingerprint "$fingerprint" --arg amd64 "$amd64" --arg arm64 "$arm64" \
  '. == {schema: 1, source_fingerprint: $fingerprint, build_day: "2026-12-30", images: {amd64: $amd64, arm64: $arm64}}' \
  "$published/images.json" >/dev/null
[[ "$(cat "$published/latest")" = true && "$(cat "$published/target")" = "$SHA" ]]
grep -F "$amd64" "$published/notes" >/dev/null
grep -F "$arm64" "$published/notes" >/dev/null
(cd "$published"; sha256sum --strict -c kairos-amd64.iso.zst.sha256 -c kairos-arm64.raw.zst.sha256 >/dev/null)
test -s "$published/kairos-amd64.iso.zst.sigstore.json"
test -s "$published/kairos-arm64.raw.zst.sigstore.json"
[[ "$(grep '^release create ' "$CALLS")" = 'release create build-42-2' ]]
[[ "$(grep '^release delete ' "$CALLS")" = "$(printf 'release delete build-%s-1\n' 5 4 3 2 1)" ]]
# A retry publishes a distinct release and never deletes the earlier run tag.
printf '[]\n' > "$RELEASES"
GITHUB_RUN_ATTEMPT=3 bash "$work/release.sh" > "$work/log" 2>&1
cmp "$published/images.json" "$PUBLISHED/build-42-3/images.json"
[[ "$(grep '^release create ' "$CALLS")" = $'release create build-42-2\nrelease create build-42-3' ]]

for missing in image-amd64.ref image-arm64.ref source-fingerprint source-fingerprint-arm64 build-day-amd64 version-arm64; do
  prepare
  rm "$work/dist/$missing"
  assert_rejected "missing $missing"
done
prepare
printf '%064d\n' 1 > "$work/dist/source-fingerprint-arm64"
assert_rejected 'cross-architecture fingerprint mismatch'
prepare
printf '2026-12-29\n' > "$work/dist/build-day-arm64"
assert_rejected 'cross-architecture build day mismatch'
prepare
printf 'v4.9.4-k3s-v1.37.4-k3s1\n' > "$work/dist/version-arm64"
assert_rejected 'cross-architecture version mismatch'
prepare
printf 'unknown\n' > "$work/dist/image-amd64.ref"
assert_rejected 'unknown image'
prepare
printf '%s\n' "$arm64" > "$work/dist/image-amd64.ref"
assert_rejected 'wrong architecture'
prepare
printf '%s\n' "${amd64/$version/v4.9.4-k3s-v1.37.4-k3s1}" > "$work/dist/image-amd64.ref"
assert_rejected 'wrong image version'
prepare
printf '%s\n' "${amd64/$REGISTRY/ghcr.io/other/image}" > "$work/dist/image-amd64.ref"
assert_rejected 'wrong repository'
prepare
printf '%s\n' "${amd64%?}" > "$work/dist/image-amd64.ref"
assert_rejected 'invalid digest'
prepare
printf 'invalid\n' > "$work/dist/source-fingerprint"
assert_rejected 'invalid fingerprint'
for invalid_day in 2026-02-29 2026-04-31 2026-13-01 2026-00-01 2026-12-00 0000-01-01 2026-1-01; do
  prepare
  printf '%s\n' "$invalid_day" > "$work/dist/build-day"
  assert_rejected "invalid date $invalid_day"
done
prepare
SOURCE_FINGERPRINT="$(printf '%064d' 1)" assert_rejected 'mismatched expected fingerprint'
prepare
BUILD_DAY=2026-12-29 assert_rejected 'mismatched expected build day'
prepare
GITHUB_RUN_ATTEMPT='' assert_rejected 'missing CI attempt'
prepare
GITHUB_RUN_ID='' assert_rejected 'missing CI run'
prepare
GITHUB_RUN_ID=invalid assert_rejected 'invalid CI run'
prepare
rm "$work/dist/kairos-arm64.raw.zst"
assert_rejected 'missing arm64 media'
prepare
rm "$work/dist/kairos-amd64.iso.zst.sigstore.json"
assert_rejected 'unsigned media'
prepare
printf 'tampered\n' >> "$work/dist/kairos-amd64.iso.zst"
assert_rejected 'corrupt media'
prepare
if FAIL_CREATE=true bash "$work/release.sh" > "$work/log" 2>&1; then
  echo 'Ignored failed release publication' >&2
  exit 1
fi
[[ "$(cat "$CALLS")" = 'release create build-42-2' ]]
# Local deterministic releases are unique across source/package build days.
prepare
GITHUB_ACTIONS=false GITHUB_RUN_ID='' GITHUB_RUN_ATTEMPT='' bash "$work/release.sh" > "$work/log" 2>&1
[[ "$(grep '^release create ' "$CALLS")" = "release create build-aaaaaaa-20261230-${fingerprint:0:12}" ]]
# Leap days are accepted when they are real calendar dates.
prepare
for metadata in build-day build-day-amd64 build-day-arm64; do
  printf '2028-02-29\n' > "$work/dist/$metadata"
done
bash "$work/release.sh" > "$work/log" 2>&1
jq -e '.build_day == "2028-02-29"' "$PUBLISHED/build-42-2/images.json" >/dev/null
printf 'Release publication tests passed\n'
