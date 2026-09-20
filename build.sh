#!/usr/bin/env bash
# Build a hardened Kairos+K3s OCI image for one arch, optionally push it and
# generate install media (ISO for amd64, RAW SD image for arm64/rpi4).
#
# CI-agnostic: all logic lives here, the CI file only sets env + calls this.
# Needs: docker (with buildx), the local docker daemon socket (auroraboot
# reads the built image via oci:).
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
#
# Outputs (in ./output): the built media (*.iso / *.raw) + *.sha256 checksums,
# output/version (bare base version, shared across arches), and when PUSH=true
# output/image.ref (pushed repo@digest). Blob-signing of media is done by CI
# (needs cosign + OIDC), not here.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=images.env
source ./images.env

: "${ARCH:?set ARCH=amd64|arm64}"
REGISTRY="${REGISTRY:-ghcr.io/trigus42/kairos-hardened}"
PUSH="${PUSH:-false}"
MEDIA="${MEDIA:-false}"

case "$ARCH" in
  amd64) BASE="$BASE_AMD64"; PLATFORM="linux/amd64"; MEDIA_SET=() ;;
  arm64) BASE="$BASE_ARM64"; PLATFORM="linux/arm64"; MEDIA_SET=(--set "disk.raw=true" --set "arch=arm64") ;;
  *) echo "ARCH must be amd64 or arm64, got '$ARCH'" >&2; exit 2 ;;
esac

# Version: base version string (from the pinned tag), shared across arches.
# e.g. v3.7.2-k3s-v1.35.0-k3s3. The per-arch OCI tag appends -<arch>; the
# release job reuses this bare version (written to output/version) for its
# rolling <version> tag.
VERSION="$(printf '%s' "$BASE" | sed -E 's/.*:[0-9.]+-standard-[a-z0-9]+-[a-z0-9]+-(v.*)@sha256:.*/\1/')"
TAG="${TAG:-${VERSION}-${ARCH}}"
IMAGE="${REGISTRY}:${TAG}"
mkdir -p output
printf '%s\n' "$VERSION" > output/version

echo ">> Building ${IMAGE} (base ${BASE})"
# Always --load so the image is in the local docker daemon: auroraboot's
# `oci:` media build reads from there. (buildx can't --push and --load in one
# invocation, and --push alone leaves nothing local for auroraboot to read —
# it then tries the remote registry and, for a private ghcr repo, fails auth.)
docker buildx build \
  --platform "$PLATFORM" \
  --build-arg "BASE_IMAGE=${BASE}" \
  --tag "$IMAGE" \
  --provenance=false \
  --load \
  .

# Push separately, then record the pushed ref by digest for downstream signing.
if [ "$PUSH" = "true" ]; then
  DIGEST="$(docker push "$IMAGE" | sed -n 's/.*digest: \(sha256:[a-f0-9]*\).*/\1/p')"
  printf '%s@%s\n' "$REGISTRY" "$DIGEST" > output/image.ref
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

# Ensure every media file has a .sha256 next to it. auroraboot emits one for
# the ISO; generate any that are missing (e.g. the RPi .raw) so checksums are
# uniform regardless of auroraboot's per-artifact behavior. Written with a
# bare filename (no path) so `sha256sum -c` works from the output dir.
( cd output
  shopt -s nullglob
  for f in *.iso *.raw; do
    [ -f "${f}.sha256" ] || sha256sum "$f" > "${f}.sha256"
  done
)

echo ">> Artifacts in ./output:"
ls -lh output
