# check=skip=InvalidDefaultArgInFrom
# All image inputs come from pinned images.env via build.sh.
ARG BASE_IMAGE
ARG KAIROS_INIT_IMAGE
ARG EFI_IMAGE
FROM ${KAIROS_INIT_IMAGE} AS kairos-init
FROM ${EFI_IMAGE} AS efi
FROM ${BASE_IMAGE}

ARG TARGETARCH
ARG MODEL
ARG K3S_VERSION
ARG K3S_SHA256
ARG GVISOR_VERSION
ARG GVISOR_SHA256
ARG IMAGE_VERSION
ARG EFI_ARCH
ARG SOURCE_FINGERPRINT
ARG BUILD_DAY

# Metadata separates source changes from daily package-maintenance publications.
LABEL org.opencontainers.image.version="${IMAGE_VERSION}" \
      org.opencontainers.image.source-fingerprint="${SOURCE_FINGERPRINT}" \
      org.opencontainers.image.build-day="${BUILD_DAY}"

# Download the pinned official binary ourselves. The provider then installs
# its standard server/agent services without re-downloading the executable.
RUN set -eu; \
    apk upgrade --no-cache; \
    apk add --no-cache curl ca-certificates linux-firmware-none; \
    case "$TARGETARCH" in amd64) asset=k3s ;; arm64) asset=k3s-arm64 ;; *) exit 1 ;; esac; \
    test -n "$K3S_VERSION"; test -n "$K3S_SHA256"; \
    curl --fail --location --silent --show-error \
        "https://github.com/k3s-io/k3s/releases/download/${K3S_VERSION}/${asset}" \
        --output /tmp/k3s; \
    printf '%s  /tmp/k3s\n' "$K3S_SHA256" | sha256sum -c -; \
    chmod 0755 /tmp/k3s; \
    mv /tmp/k3s /usr/bin/k3s

# Install the verified full runtime at build time; boot never downloads binaries.
COPY scripts/install-gvisor.sh /usr/libexec/install-gvisor
RUN sh /usr/libexec/install-gvisor "$GVISOR_VERSION" "$TARGETARCH" "$GVISOR_SHA256" && \
    rm /usr/libexec/install-gvisor

# Official Kairos Factory flow. Alpine keeps OpenRC; model selects generic
# amd64 or the Raspberry Pi kernel/firmware. Both stages use matching inputs.
# Upstream verifies its service installer against K3s's published checksum.
RUN --mount=type=bind,from=kairos-init,src=/kairos-init,dst=/kairos-init \
    INSTALL_K3S_SKIP_DOWNLOAD=true /kairos-init --stage install \
        --model "$MODEL" --provider k3s --provider-k3s-version "$K3S_VERSION" \
        --version "$IMAGE_VERSION"

# SDK/agent EFI lookup accepts these genuine Hadron paths without changing
# Alpine's identity. Copy AFTER distro package installation so GRUB and its
# modules remain from the same donor. No Secure Boot enrollment is implied.
COPY --from=efi /usr/share/efi/ /usr/share/efi/
COPY --from=efi /usr/lib/grub/${EFI_ARCH}-efi/ /usr/lib/grub/${EFI_ARCH}-efi/

# AppArmor activation still requires the lsm=apparmor boot argument.
# Hardware/storage packages are generic; no cluster or network configuration.
# zram-init must stay disabled and unsized: its packaged defaults also mount
# /tmp, which must not replace Kairos's hardened temporary filesystem.
RUN apk add --no-cache apparmor apparmor-profiles apparmor-utils \
        linux-firmware-amdgpu linux-firmware-rtw89 linux-firmware-rtl_nic linux-firmware-brcm \
        open-iscsi open-iscsi-openrc nfs-utils nfs-utils-openrc \
        zram-init zram-init-openrc iw iputils-arping && \
    rc-update add apparmor boot && \
    printf 'num_devices=0\n' > /etc/conf.d/zram-init && \
    if [ "$TARGETARCH" = amd64 ]; then apk add --no-cache amd-ucode; fi

# Alpine's runc attachment only covers /usr/bin; K3s executes its bundled runc.
# Preserve the peer=runc label expected by containerd's signal receive policy.
COPY scripts/apparmor/runc /etc/apparmor.d/runc

# Alpine coreutils provides sort under /usr/bin, while LVM's packaged
# blkdeactivate hard-codes /bin/sort. Keep its real dependency checks intact.
RUN test -x /usr/bin/sort && test -x /bin/mountpoint && \
    grep -Fq 'SORT_MNT=(/bin/sort -r -k 4)' /sbin/blkdeactivate && \
    grep -Fq 'MOUNTPOINT="/usr/bin/mountpoint"' /sbin/blkdeactivate && \
    sed -i -e 's|SORT_MNT=(/bin/sort -r -k 4)|SORT_MNT=(/usr/bin/sort -r -k 4)|' \
        -e 's|MOUNTPOINT="/usr/bin/mountpoint"|MOUNTPOINT="/bin/mountpoint"|' /sbin/blkdeactivate

# Generate the initrd only after hardware firmware is present; network boot
# needs the NIC firmware before it can download the live root filesystem.
RUN --mount=type=bind,from=kairos-init,src=/kairos-init,dst=/kairos-init \
    /kairos-init --stage init --model "$MODEL" \
        --provider k3s --provider-k3s-version "$K3S_VERSION" \
        --version "$IMAGE_VERSION"

# Keep Factory's init flow, but wait for carrier instead of choosing the first
# Ethernet port. The helpers contain no deployment identities or credentials.
COPY scripts/initrd-network.sh /usr/libexec/kairos-initrd-network
COPY scripts/prepare-initrd.sh /usr/libexec/prepare-kairos-initrd
RUN sh /usr/libexec/prepare-kairos-initrd

# Prepare persistent K3s configuration before either OpenRC server/agent service.
COPY scripts/gvisor.openrc /etc/init.d/gvisor
COPY scripts/gvisor-config/ /usr/share/gvisor/
RUN chmod 0755 /etc/init.d/gvisor && \
    chmod 0644 /usr/share/gvisor/* && \
    rc-update add gvisor boot

COPY scripts/verify-image.sh /usr/libexec/verify-kairos-image
RUN sh /usr/libexec/verify-kairos-image "$K3S_VERSION" "$TARGETARCH" "$IMAGE_VERSION" "$K3S_SHA256" "$GVISOR_VERSION"
