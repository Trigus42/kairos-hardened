#!/bin/sh
# Replace only the Alpine Factory DHCP helpers, then regenerate its initrd.
set -eu
factory_init_script=/usr/share/mkinitfs/initramfs-init
network_helpers=/usr/libexec/kairos-initrd-network
staged_init_script=$(mktemp)
trap 'rm -f "$staged_init_script"' EXIT HUP INT TERM
awk '
    FNR == NR { helpers = helpers $0 "\n"; next }
    /^# uses the first network interface with state '\''up'\''\.$/ {
        count++; skipping = 1; printf "%s\n", helpers; next
    }
    skipping && /^is_url\(\) \{$/ { skipping = 0; closed++ }
    !skipping { print }
    END { if (count != 1 || closed != 1 || skipping) exit 1 }
' "$network_helpers" "$factory_init_script" > "$staged_init_script"
sh -n "$staged_init_script"
cat "$staged_init_script" > "$factory_init_script"
for kernel_config in /boot/config-*; do
    [ -f "$kernel_config" ] || continue
    kernel_version=${kernel_config#/boot/config-}
    mkinitfs -o /boot/initrd "$kernel_version"
done
