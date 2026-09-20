# Hardened Kairos + K3s image.
#
# BASE_IMAGE is passed per-arch by build.sh (pinned tag + sha256 digest).
# Do not hardcode a default: an unpinned build is a supply-chain hole.
ARG BASE_IMAGE
FROM ${BASE_IMAGE}

# Layer AppArmor userland + boot service onto the Alpine base.
# The base ships no AppArmor tools; the `lsm=apparmor` kernel arg is set at
# boot/cloud-init time, not here (Dockerfile can't set kernel cmdline).
RUN apk add --no-cache apparmor apparmor-profiles apparmor-utils && \
    rc-update add apparmor boot
