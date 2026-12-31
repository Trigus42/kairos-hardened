#!/bin/sh
# Build-time only: install every file from the checksum-pinned full release.
set -eu
version=${1:?gVisor point release}
arch=${2:?target architecture}
sha256=${3:?gVisor archive SHA256}
destination=${4:-/usr/libexec/gvisor}
shim_link=${5:-/usr/bin/containerd-shim-runsc-v1}
case "$arch" in
    amd64) release_arch=x86_64 ;;
    arm64) release_arch=aarch64 ;;
    *) echo "Unsupported gVisor architecture: $arch" >&2; exit 1 ;;
esac
printf '%s\n' "$version" | grep -Eq '^[0-9]{8}\.[0-9]+$'
printf '%s\n' "$sha256" | grep -Eq '^[a-f0-9]{64}$'
umask 022
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT HUP INT TERM
archive=$work/gvisor.tar.bz2
curl --fail --location --silent --show-error --proto '=https' --proto-redir '=https' \
    "https://storage.googleapis.com/gvisor/releases/release/$version/$release_arch/gvisor.tar.bz2" \
    --output "$archive"
printf '%s  %s\n' "$sha256" "$archive" | sha256sum -c -
mkdir "$work/bundle"
tar -xjf "$archive" -C "$work/bundle"
test -s "$work/bundle/runsc"
test -s "$work/bundle/containerd-shim-runsc-v1"
test -s "$work/bundle/gvisor-bin/gvisor_sentry"
# Sidecars may re-execute after dropping privileges; keep the full tree readable
# and executable by every user, independently of the archive's original modes.
find "$work/bundle" -type d -exec chmod 0755 {} +
find "$work/bundle" -type f -exec chmod 0755 {} +
test ! -e "$destination"
test ! -e "$shim_link"
test ! -L "$shim_link"
mkdir -p "$(dirname "$destination")" "$(dirname "$shim_link")"
mv "$work/bundle" "$destination"
# containerd task recovery resolves runtime_type via PATH, not runtime_path.
# Keep the full distribution together; expose only the shim's canonical name.
ln -s "$destination/containerd-shim-runsc-v1" "$shim_link"
