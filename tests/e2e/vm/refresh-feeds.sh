#!/bin/sh
# Run only on a disposable CI overlay. Keep opkg's keys and signature policy.
set -eu
umask 077
fail() { echo "VM feed provisioning: $*" >&2; exit 1; }
[ -f /tmp/e2e-owned-overlay ] && grep -Eq 'QEMU|Standard PC' /sys/class/dmi/id/product_name /sys/class/dmi/id/sys_vendor || fail 'not an owned OpenWrt guest'
. /etc/openwrt_release
[ "$DISTRIB_RELEASE:$DISTRIB_TARGET:$DISTRIB_ARCH" = '23.05.5:x86/64:x86_64' ] || fail 'image changed; revalidate the signed release feeds'
grep -Eq '^option check_signature([[:space:]]+1)?$' /etc/opkg.conf || fail 'package signature checking required'
for file in /etc/opkg.conf /etc/opkg/*.conf; do
    [ "$file" = /etc/opkg/distfeeds.conf ] || ! grep -Eq '^[[:space:]]*src(/gz)?[[:space:]]' "$file" || fail 'unexpected additional feed'
done
w=$(mktemp -d /tmp/e2e-feeds.XXXXXX); trap 'rm -rf "$w"' EXIT
root=https://archive.openwrt.org/releases/23.05.5
printf '%s\n' "src/gz openwrt_core $root/targets/x86/64/packages" >"$w/feeds"
for feed in base luci packages routing telephony; do printf '%s\n' "src/gz openwrt_$feed $root/packages/x86_64/$feed" >>"$w/feeds"; done
cp "$w/feeds" /etc/opkg/distfeeds.conf
rc=1; sigs=0
for attempt in 1 2 3; do
    rc=0; opkg update >"$w/log" 2>&1 || rc=$?
    sigs=$(grep -c '^Signature check passed\.$' "$w/log" || :)
    [ "$rc:$sigs" = 0:6 ] && break
    echo "opkg update attempt $attempt/3 failed (status=$rc signatures=$sigs/6); retrying..." >&2
    sleep 3
done
[ "$rc:$sigs" = 0:6 ] || { tail -20 "$w/log" >&2; fail "opkg status=$rc signatures=$sigs/6"; }
echo 'PASS all six official archived feeds authenticated by guest opkg'
