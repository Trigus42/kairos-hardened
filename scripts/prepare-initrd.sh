#!/bin/sh
# Replace only the Alpine Factory DHCP helpers, then regenerate its initrd.
set -eu
init=/usr/share/mkinitfs/initramfs-init
helpers=/usr/libexec/kairos-initrd-network
stage=$(mktemp)
trap 'rm -f "$stage"' EXIT HUP INT TERM
awk '
    FNR == NR { helpers = helpers $0 "\n"; next }
    /^# uses the first network interface with state '\''up'\''\.$/ {
        count++; skipping = 1; printf "%s\n", helpers; next
    }
    skipping && /^is_url\(\) \{$/ { skipping = 0; closed++ }
    !skipping { print }
    END { if (count != 1 || closed != 1 || skipping) exit 1 }
' "$helpers" "$init" > "$stage"
sh -n "$stage"
cat "$stage" > "$init"
for config in /boot/config-*; do
    [ -f "$config" ] || continue
    mkinitfs -o /boot/initrd "${config#/boot/config-}"
done
