#!/bin/sh
# Alpine initramfs DHCP helpers; sourced into the Factory init script.
# Bring Ethernet interfaces up before inspecting carrier. Never choose WLAN
# or a disconnected first port solely because it was enumerated first.
UDEV_SETTLE_TIMEOUT_SECONDS=10
CARRIER_CHECK_ATTEMPTS=10
CARRIER_CHECK_INTERVAL_SECONDS=1
DHCP_RETRY_DELAY_SECONDS=10

ip_choose_if() {
    for link in "$ROOT"/sys/class/net/*; do
        [ -d "$link" ] || continue
        [ "${link##*/}" != lo ] || continue
        [ ! -d "$link/wireless" ] || continue
        [ "$(cat "$link/type" 2>/dev/null)" = 1 ] || continue
        ifconfig "${link##*/}" up || continue
    done
    for link in "$ROOT"/sys/class/net/*; do
        [ -d "$link" ] || continue
        [ "${link##*/}" != lo ] || continue
        [ ! -d "$link/wireless" ] || continue
        [ "$(cat "$link/type" 2>/dev/null)" = 1 ] || continue
        [ "$(cat "$link/carrier" 2>/dev/null)" = 1 ] || continue
        printf '%s\n' "${link##*/}"
        return 0
    done
    return 1
}

configure_ip() {
    udevadm settle --timeout="$UDEV_SETTLE_TIMEOUT_SECONDS"
    device=
    attempt=0
    while [ "$attempt" -lt "$CARRIER_CHECK_ATTEMPTS" ]; do
        if device=$(ip_choose_if); then
            break
        fi
        sleep "$CARRIER_CHECK_INTERVAL_SECONDS"
        attempt=$((attempt + 1))
    done
    if [ -z "$device" ]; then
        echo "ERROR: IP requested but no connected Ethernet device was found"
        return 1
    fi
    if [ ! -e "$ROOT"/usr/share/udhcpc/default.script ]; then
        echo "ERROR: DHCP requested but not present in initrd"
        return 1
    fi
    ebegin "Obtaining IP via DHCP ($device)"
    ifconfig "$device" 0.0.0.0
    udhcpc -i "$device" -f -q -n -S -A "$DHCP_RETRY_DELAY_SECONDS"
    result=$?
    eend_no_break "$result"
    return "$result"
}
