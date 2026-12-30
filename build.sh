#!/usr/bin/env bash
# Build a hardened Kairos+K3s OCI image for one arch, optionally push it and
# generate install media (ISO for amd64, RAW SD image for arm64/rpi4).
#
# CI-agnostic: all logic lives here, the CI file only sets env + calls this.
# Needs: jq, docker (with buildx) + the local docker daemon socket (auroraboot
# reads the built image via oci:), and zstd (media compression). All present
# on GitHub's ubuntu runners; on other hosts install them.
#
# Usage:
#   ARCH=amd64|arm64 [REGISTRY=...] [PUSH=true] [MEDIA=true] ./build.sh
#
# Env:
#   ARCH      required. amd64 -> server, arm64 -> rpi4 agent.
#   REGISTRY  image repo (default ghcr.io/trigus42/kairos-hardened).
#   TAG       image tag  (default: derived from images.env versions + arch).
#   PUSH      push the OCI image (default false -> load into local daemon).
#   MEDIA     also build install media into ./output (default false).
#   SOURCE_FINGERPRINT  CI build-source fingerprint (optional locally).
#   BUILD_DAY  fixed-CET publication date (defaults to today's date).
#
# Outputs (in ./output): zstd-compressed media (*.iso.zst / *.raw.zst) +
# *.zst.sha256 checksums, output/version (OS + selected K3s), build-day and
# source-fingerprint, plus architecture-suffixed copies for release assembly.
# When PUSH=true, output/image.ref (pushed repo@digest) remains the signing
# input; output/image-${ARCH}.ref records the versioned repo:tag@digest for
# releases, and output/provenance.json holds the BuildKit predicate.
# Blob-signing of the compressed media is done by CI (needs cosign + OIDC).
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=images.env
source ./images.env

: "${ARCH:?set ARCH=amd64|arm64}"
REGISTRY="${REGISTRY:-ghcr.io/trigus42/kairos-hardened}"
PUSH="${PUSH:-false}"
MEDIA="${MEDIA:-false}"
SOURCE_FINGERPRINT="${SOURCE_FINGERPRINT:-}"
BUILD_DAY="${BUILD_DAY:-$(TZ=Etc/GMT-1 date +%F)}"

case "$ARCH" in
  amd64) BASE="$BASE_AMD64"; K3S="$K3S_AMD64"; GVISOR="$GVISOR_AMD64"; EFI="$EFI_AMD64"; EFI_ARCH=x86_64; MODEL=generic; PLATFORM="linux/amd64"; MEDIA_SET=() ;;
  arm64) BASE="$BASE_ARM64"; K3S="$K3S_ARM64"; GVISOR="$GVISOR_ARM64"; EFI="$EFI_ARM64"; EFI_ARCH=arm64; MODEL=rpi4; PLATFORM="linux/arm64"; MEDIA_SET=(--set "disk.raw=true" --set "arch=arm64") ;;
  *) echo "ARCH must be amd64 or arm64, got '$ARCH'" >&2; exit 2 ;;
esac

K3S_VERSION="${K3S%@sha256:*}"
K3S_SHA256="${K3S##*@sha256:}"
if [[ "${K3S_AMD64%@sha256:*}" != "${K3S_ARM64%@sha256:*}" ]]; then
  echo "K3s versions must match across architectures" >&2
  exit 2
fi
if [[ ! "$K3S_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+\+k3s[0-9]+$ || ! "$K3S_SHA256" =~ ^[a-f0-9]{64}$ ]]; then
  echo "Expected pinned stable K3s release and SHA256" >&2
  exit 2
fi

if [[ "${GVISOR_AMD64%@sha256:*}" != "${GVISOR_ARM64%@sha256:*}" ]]; then
  echo "gVisor versions must match across architectures" >&2
  exit 2
fi
for pin in "$GVISOR_AMD64" "$GVISOR_ARM64"; do
  if [[ ! "$pin" =~ ^release-[0-9]{8}\.[0-9]+@sha256:[a-f0-9]{64}$ ]]; then
    echo "Expected pinned stable gVisor release and SHA256" >&2
    exit 2
  fi
done
GVISOR_VERSION="${GVISOR%@sha256:*}"
GVISOR_VERSION="${GVISOR_VERSION#release-}"
GVISOR_SHA256="${GVISOR##*@sha256:}"

# Release identity follows the Factory and selected K3s, not the base distro.
KAIROS_VERSION="${KAIROS_INIT##*:v}"
KAIROS_VERSION="v${KAIROS_VERSION%@sha256:*}"
VERSION="${KAIROS_VERSION}-k3s-${K3S_VERSION//+/-}"
TAG="${TAG:-${VERSION}-${ARCH}}"
IMAGE="${REGISTRY}:${TAG}"
mkdir -p output
# A failed or local-only rebuild must not leave an earlier digest to sign.
rm -f output/image.ref "output/image-${ARCH}.ref" output/provenance.json
printf '%s\n' "$VERSION" > output/version
printf '%s\n' "$SOURCE_FINGERPRINT" > output/source-fingerprint
printf '%s\n' "$BUILD_DAY" > output/build-day
printf '%s\n' "$VERSION" > "output/version-${ARCH}"
printf '%s\n' "$SOURCE_FINGERPRINT" > "output/source-fingerprint-${ARCH}"
printf '%s\n' "$BUILD_DAY" > "output/build-day-${ARCH}"

echo ">> Building ${IMAGE} (base ${BASE})"
# Re-run package installation and Factory stages to pick up repository fixes
# even when all image inputs remain pinned to the same digests.
# --load keeps the image local for AuroraBoot. Docker's classic image store
# cannot load embedded attestations. Export full build-record provenance via
# metadata instead (independent of --provenance), then attest it in CI.
BUILDX_METADATA_PROVENANCE=max docker buildx build \
  --no-cache \
  --platform "$PLATFORM" \
  --build-arg "BASE_IMAGE=${BASE}" \
  --build-arg "KAIROS_INIT_IMAGE=${KAIROS_INIT}" \
  --build-arg "EFI_IMAGE=${EFI}" \
  --build-arg "EFI_ARCH=${EFI_ARCH}" \
  --build-arg "MODEL=${MODEL}" \
  --build-arg "K3S_VERSION=${K3S_VERSION}" \
  --build-arg "K3S_SHA256=${K3S_SHA256}" \
  --build-arg "GVISOR_VERSION=${GVISOR_VERSION}" \
  --build-arg "GVISOR_SHA256=${GVISOR_SHA256}" \
  --build-arg "IMAGE_VERSION=${VERSION}" \
  --build-arg "SOURCE_FINGERPRINT=${SOURCE_FINGERPRINT}" \
  --build-arg "BUILD_DAY=${BUILD_DAY}" \
  --tag "$IMAGE" \
  --metadata-file output/build-metadata.json \
  --provenance=false \
  --load \
  .

# Push separately, then record the pushed ref by digest for downstream signing.
if [ "$PUSH" = "true" ]; then
  # Extract provenance before publishing; never publish without a predicate.
  jq -e --arg platform "$PLATFORM" \
    '(."buildx.build.provenance" // .["buildx.build.provenance/" + $platform]) | select(.buildType == "https://mobyproject.org/buildkit@v1")' \
    output/build-metadata.json > output/provenance.json
  DIGEST="$(docker push "$IMAGE" | sed -n 's/.*digest: \(sha256:[a-f0-9]*\).*/\1/p')"
  if [[ ! "$DIGEST" =~ ^sha256:[a-f0-9]{64}$ ]]; then
    echo "docker push did not return a single SHA256 digest" >&2
    exit 1
  fi
  printf '%s@%s\n' "$REGISTRY" "$DIGEST" > output/image.ref
  printf '%s@%s\n' "$IMAGE" "$DIGEST" > "output/image-${ARCH}.ref"
  echo ">> Pushed $(cat output/image.ref)"
fi

if [ "$MEDIA" != "true" ]; then
  echo ">> MEDIA!=true, skipping install-media build."
  exit 0
fi

# Build install media from the just-built image via the local docker daemon.
# amd64 -> ISO (default), arm64 -> RAW SD image (disk.raw + arch).
echo ">> Building install media for ${ARCH} into ./output"
docker run --rm --privileged \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "$PWD/output:/output" \
  "$AURORABOOT" \
  --set "disable_http_server=true" \
  --set "disable_netboot=true" \
  --set "state_dir=/output" \
  --set "container_image=oci:${IMAGE}" \
  "${MEDIA_SET[@]}"

# Compress each media file with zstd (raw images are mostly empty partition
# space and shrink hugely), then checksum the COMPRESSED artifact — that is
# what gets released, downloaded and verified before decompressing to flash.
# Drop the uncompressed media and any stale checksum auroraboot emitted for it.
( cd output
  shopt -s nullglob
  for f in *.iso *.raw; do
    zstd -q --rm -19 -T0 "$f"      # -> $f.zst, removes $f (-T0 = all cores)
    rm -f "${f}.sha256"            # stale checksum of the uncompressed file
    sha256sum "${f}.zst" > "${f}.zst.sha256"  # bare filename for `sha256sum -c`
  done
)

echo ">> Artifacts in ./output:"
ls -lh output
