#!/bin/sh
# Run inside the image on its native architecture; never load host modules.
set -eu
expected_version=${1:?expected K3s version}
arch=${2:?target architecture}
image_version=${3:?image version}
expected_sha256=${4:?K3s checksum}
gvisor_version=${5:?expected gVisor version}

for command in k3s apparmor_parser iscsiadm iscsid mount.nfs wpa_supplicant iw connmanctl arping timeout ip stat findmnt blkid mountpoint zramctl zram-init mkswap swapon; do
    command -v "$command" >/dev/null
done
# LVM's install preflight must find the real Alpine sort executable.
test -x /usr/bin/sort
grep -Fq 'SORT_MNT=(/usr/bin/sort -r -k 4)' /sbin/blkdeactivate
test -x /bin/mountpoint
grep -Fq 'MOUNTPOINT="/bin/mountpoint"' /sbin/blkdeactivate
# Factory must retain the verified executable, not replace it via its installer.
printf '%s  /usr/bin/k3s\n' "$expected_sha256" | sha256sum -c -
k3s --version | grep -F "k3s version $expected_version "
grep -Fx "KAIROS_SOFTWARE_VERSION=\"$expected_version\"" /etc/kairos-release
grep -Fx "KAIROS_VERSION=\"$image_version\"" /etc/kairos-release
test -e /etc/runlevels/boot/apparmor
# Compile without loading host policy; installed OpenRC loads it at boot.
apparmor_parser --skip-kernel-load --skip-cache /etc/apparmor.d/runc
test -x /etc/init.d/iscsid
test -x /etc/init.d/zram-init
# Installing the package must not provision swap or mask /tmp by default.
grep -Fx 'num_devices=0' /etc/conf.d/zram-init
test ! -e /etc/runlevels/boot/zram-init
test ! -e /etc/runlevels/default/zram-init

# The full gVisor distribution stays together so unprivileged Sentries can
# re-execute sidecars without PATH lookup, runtime downloads or host mounts.
/usr/libexec/gvisor/runsc --version | grep -Fx "runsc version release-$gvisor_version"
test -x /usr/libexec/gvisor/containerd-shim-runsc-v1
# A fresh process with only standard system paths must rediscover the shim.
test "$(PATH=/usr/bin:/bin command -v containerd-shim-runsc-v1)" = /usr/bin/containerd-shim-runsc-v1
test /usr/bin/containerd-shim-runsc-v1 -ef /usr/libexec/gvisor/containerd-shim-runsc-v1
test -x /usr/libexec/gvisor/gvisor-bin/gvisor_sentry
test -z "$(find /usr/libexec/gvisor -type f ! -perm -005 -print)"
test -z "$(find /usr/libexec/gvisor -type d ! -perm -005 -print)"
test -x /etc/init.d/gvisor
test -e /etc/runlevels/boot/gvisor
# Invoke the oneshot in the native image to verify its persistent outputs.
# Load OpenRC's real reporting helpers without requiring a booted runlevel;
# OpenRC shell helpers expect unset environment variables to expand as empty.
set +u
# shellcheck source=/dev/null
. /etc/init.d/functions.sh
# shellcheck source=/dev/null
. /etc/init.d/gvisor
start
set -u
cmp /usr/share/gvisor/config-v3.toml.tmpl /var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.tmpl
cmp /usr/share/gvisor/runsc.toml /var/lib/rancher/k3s/agent/etc/containerd/runsc.toml

# These are the agent's recognized EFI lookup paths, with genuine shim and
# GRUB from one pinned donor. Required modules must match that GRUB build.
case "$arch" in
    amd64) efi_arch=x86_64; shim_arch=x86_64; efi_binary=grubx64.efi ;;
    arm64) efi_arch=arm64; shim_arch=aarch64; efi_binary=grubaa64.efi ;;
    *) echo "Unsupported architecture: $arch" >&2; exit 1 ;;
esac
test -s "/usr/share/efi/$shim_arch/shim.efi"
test -s "/usr/lib/grub/$efi_arch-efi/$efi_binary"
for module in loopback squash4 xzio gzio regexp; do
    test -s "/usr/lib/grub/$efi_arch-efi/$module.mod"
done

check_feature() {
    grep -Eq "^CONFIG_$1=(y|m)$" "$config"
}

for config in /boot/config-*; do
    test -f "$config"
    check_feature SWAP
    check_feature MEMCG
    check_feature CGROUPS
    check_feature ZRAM
    check_feature ISCSI_TCP
    check_feature NFS_FS
    check_feature NFS_V4
    check_feature SECURITY_APPARMOR
    case "$arch" in
        amd64)
            check_feature DRM_AMDGPU
            check_feature RTW89_8852BE
            ;;
        arm64) ;;
        *) echo "Unsupported architecture: $arch" >&2; exit 1 ;;
    esac
    # Report capability, not a machine-specific compressor choice.
    grep -E '^CONFIG_ZRAM_(BACKEND_.*|DEF_COMP)=' "$config"
done

if [ "$arch" = amd64 ]; then
    # Verify the boot artifact, not only the installed rootfs packages.
    initrd_files=$(mktemp)
    trap 'rm -f "$initrd_files"' EXIT HUP INT TERM
    gzip -dc /boot/initrd | cpio -t > "$initrd_files"
    grep -Eq '^(usr/)?lib/firmware/rtl_nic/[^/]+$' "$initrd_files"
    grep -Eq '^(usr/)?lib/modules/[^/]+/kernel/drivers/net/ethernet/realtek/r8169\.ko' "$initrd_files"
    # Firmware filenames can be compressed by the distribution.
    set -- /lib/firmware/amdgpu/*
    test -f "$1"
    set -- /lib/firmware/rtw89/rtw8852b_fw.bin*
    test -f "$1"
fi
