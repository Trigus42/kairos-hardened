#!/usr/bin/env bash
# Exercise release naming, cross-arch consistency and signing inputs without
# building an image or reaching a registry. All outputs live in a disposable dir.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cp "$root/build.sh" "$root/images.env" "$work/"
mkdir "$work/bin"
cat > "$work/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$CALLS"
case "$1" in
  buildx)
    if [[ "${OMIT_PROVENANCE:-false}" = true ]]; then
      printf '{}\n' > output/build-metadata.json
    else
      key=buildx.build.provenance
      [[ "$ARCH" != arm64 ]] || key=buildx.build.provenance/linux/arm64
      printf '{"%s":{"buildType":"https://mobyproject.org/buildkit@v1"}}\n' "$key" > output/build-metadata.json
    fi
    ;;
  push)
    if [[ "${OMIT_DIGEST:-false}" != true ]]; then
      printf 'tag: digest: sha256:%064d size: 123\n' 1
    fi
    ;;
  *) echo "Unexpected Docker operation: $*" >&2; exit 1 ;;
esac
DOCKER
chmod +x "$work/bin/docker"
export PATH="$work/bin:$PATH" CALLS="$work/calls"
# shellcheck source-path=SCRIPTDIR source=../images.env
source "$root/images.env"
selected_k3s="${K3S_AMD64%@*}"
selected_gvisor="${GVISOR_AMD64%@*}"
factory="${KAIROS_INIT#*:}"
expected_factory="${factory%@*}"
fingerprint="$(printf '%064d' 2)"
# A future stable release catches accidental reuse of the distro version.
sed "s/${selected_k3s}/v9.99.0+k3s2/g" "$root/images.env" > "$work/images.env"
for arch in amd64 arm64; do
  ARCH="$arch" BUILD_DAY=2026-12-30 SOURCE_FINGERPRINT="$fingerprint" REGISTRY=example.invalid/image PUSH=false MEDIA=false bash "$work/build.sh" > "$work/log" 2>&1
  [[ "$(cat "$work/output/version")" = "$expected_factory-k3s-v9.99.0-k3s2" ]]
  [[ "$(cat "$work/output/version-$arch")" = "$expected_factory-k3s-v9.99.0-k3s2" ]]
  [[ "$(cat "$work/output/source-fingerprint")" = "$fingerprint" ]]
  [[ "$(cat "$work/output/source-fingerprint-$arch")" = "$fingerprint" ]]
  [[ "$(cat "$work/output/build-day")" = 2026-12-30 ]]
  [[ "$(cat "$work/output/build-day-$arch")" = 2026-12-30 ]]
  test ! -e "$work/output/image-$arch.ref"
  grep -F -- "--tag example.invalid/image:$expected_factory-k3s-v9.99.0-k3s2-$arch" "$CALLS" >/dev/null
  grep -F -- '--build-arg K3S_VERSION=v9.99.0+k3s2' "$CALLS" >/dev/null
  grep -F -- "--build-arg GVISOR_VERSION=${selected_gvisor#release-}" "$CALLS" >/dev/null
  grep -F -- 'buildx build --no-cache ' "$CALLS" >/dev/null
  grep -F -- '--build-arg BUILD_DAY=2026-12-30' "$CALLS" >/dev/null
  if [[ "$arch" = amd64 ]]; then
    grep -F -- '--build-arg MODEL=generic' "$CALLS" >/dev/null
    grep -F -- "--build-arg EFI_IMAGE=$EFI_AMD64" "$CALLS" >/dev/null
    grep -F -- '--build-arg EFI_ARCH=x86_64' "$CALLS" >/dev/null
    grep -F -- "--build-arg GVISOR_SHA256=${GVISOR_AMD64##*@sha256:}" "$CALLS" >/dev/null
  else
    grep -F -- '--build-arg MODEL=rpi4' "$CALLS" >/dev/null
    grep -F -- "--build-arg EFI_IMAGE=$EFI_ARM64" "$CALLS" >/dev/null
    grep -F -- '--build-arg EFI_ARCH=arm64' "$CALLS" >/dev/null
    grep -F -- "--build-arg GVISOR_SHA256=${GVISOR_ARM64##*@sha256:}" "$CALLS" >/dev/null
  fi
  : > "$CALLS"
done
for arch in amd64 arm64; do
  ARCH="$arch" REGISTRY=example.invalid/image PUSH=true MEDIA=false bash "$work/build.sh" > "$work/log" 2>&1
  [[ "$(cat "$work/output/image.ref")" = "example.invalid/image@sha256:$(printf '%064d' 1)" ]]
  [[ "$(cat "$work/output/image-$arch.ref")" = "example.invalid/image:$expected_factory-k3s-v9.99.0-k3s2-$arch@sha256:$(printf '%064d' 1)" ]]
  jq -e '.buildType == "https://mobyproject.org/buildkit@v1"' "$work/output/provenance.json" >/dev/null
done

: > "$CALLS"
if ARCH=amd64 PUSH=true MEDIA=false OMIT_PROVENANCE=true bash "$work/build.sh" > "$work/log" 2>&1; then
  echo 'Build published without provenance' >&2
  exit 1
fi
if grep -q '^push ' "$CALLS"; then
  echo 'Build pushed despite missing provenance' >&2
  exit 1
fi
test ! -e "$work/output/image.ref"
test ! -e "$work/output/image-amd64.ref"
# Restore an earlier ref to test stale publication-input removal below.
printf 'example.invalid/image@sha256:%064d\n' 1 > "$work/output/image.ref"
printf 'example.invalid/image:old-amd64@sha256:%064d\n' 1 > "$work/output/image-amd64.ref"

# The previous successful push's ref must also be removed on failure.
if ARCH=amd64 REGISTRY=example.invalid/image PUSH=true MEDIA=false OMIT_DIGEST=true bash "$work/build.sh" > "$work/log" 2>&1; then
  echo 'Build accepted a push without a digest' >&2
  exit 1
fi
test ! -e "$work/output/image.ref"
test ! -e "$work/output/image-amd64.ref"
grep -F 'docker push did not return a single SHA256 digest' "$work/log" >/dev/null

# An architecture-specific upgrade must not produce inconsistent releases.
sed "s/^K3S_ARM64=${selected_k3s}/K3S_ARM64=v9.99.1+k3s1/" "$root/images.env" > "$work/images.env"
: > "$CALLS"
if ARCH=amd64 PUSH=false MEDIA=false bash "$work/build.sh" > "$work/log" 2>&1; then
  echo 'Build accepted mismatched architecture versions' >&2
  exit 1
fi
test ! -s "$CALLS"
grep -F 'K3s versions must match across architectures' "$work/log" >/dev/null

# Prereleases must not replace stable production inputs.
sed "s/${selected_k3s}/v9.99.0-rc1+k3s1/g" "$root/images.env" > "$work/images.env"
if ARCH=amd64 PUSH=false MEDIA=false bash "$work/build.sh" > "$work/log" 2>&1; then
  echo 'Build accepted a Kubernetes prerelease' >&2
  exit 1
fi
test ! -s "$CALLS"
grep -F 'Expected pinned stable K3s release and SHA256' "$work/log" >/dev/null
# Both runtime archives must come from the same stable point release.
sed "s/^GVISOR_ARM64=${selected_gvisor}/GVISOR_ARM64=release-20990101.1/" "$root/images.env" > "$work/images.env"
: > "$CALLS"
if ARCH=amd64 PUSH=false MEDIA=false bash "$work/build.sh" > "$work/log" 2>&1; then
  echo 'Build accepted mismatched gVisor releases' >&2
  exit 1
fi
test ! -s "$CALLS"
grep -F 'gVisor versions must match across architectures' "$work/log" >/dev/null

for invalid in release-20990101.1-rc1 master latest release-20990101; do
  sed "s/${selected_gvisor}/${invalid}/g" "$root/images.env" > "$work/images.env"
  if ARCH=amd64 PUSH=false MEDIA=false bash "$work/build.sh" > "$work/log" 2>&1; then
    echo "Build accepted unstable gVisor input: $invalid" >&2
    exit 1
  fi
  test ! -s "$CALLS"
  grep -F 'Expected pinned stable gVisor release and SHA256' "$work/log" >/dev/null
done
# Even an unselected architecture must retain a valid archive checksum.
sed '/^GVISOR_ARM64=/s/@sha256:.*/@sha256:invalid/' "$root/images.env" > "$work/images.env"
if ARCH=amd64 PUSH=false MEDIA=false bash "$work/build.sh" > "$work/log" 2>&1; then
  echo 'Build accepted an invalid arm64 gVisor checksum' >&2
  exit 1
fi
test ! -s "$CALLS"
grep -F 'Expected pinned stable gVisor release and SHA256' "$work/log" >/dev/null

printf 'Build publication tests passed\n'
