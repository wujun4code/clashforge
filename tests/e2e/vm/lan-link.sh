#!/bin/sh
# Guest-only, temporary netifd LAN client link. No persistent UCI, nft/iptables
# additions, masquerade, host interfaces or modifications to existing devices.
set -eu
umask 077
state=/tmp/e2e-lanclient-owned
dev=cflanprobe0
net=cfe2elan
fail() { echo "LAN client fixture: $*" >&2; exit 1; }
[ -f /etc/openwrt_release ] && grep -Eq 'QEMU|Standard PC' /sys/class/dmi/id/product_name /sys/class/dmi/id/sys_vendor || fail 'requires OpenWrt QEMU guest'
zone_ok() {
    # Actual dispatch into fw4's existing LAN zone, not a test-created accept.
    nft list chain inet fw4 forward | grep -Eq "iifname .*\"$dev\".*jump forward_lan"
}
cleanup() {
    [ -d "$state" ] || return 0
    if [ -e "$state/ifindex" ] && [ -e "/sys/class/net/$dev" ]; then
        [ "$(cat "/sys/class/net/$dev/ifindex")" = "$(cat "$state/ifindex")" ] || fail 'link ownership changed; not removing it'
        if [ -e "$state/network" ] && [ -n "$(ubus list "network.interface.$net")" ]; then
            [ "$(ubus call "network.interface.$net" status | jsonfilter -e '@.device')" = "$dev" ] || fail 'network ownership changed'
            ubus call "network.interface.$net" remove >/dev/null || fail 'removing temporary netifd network'
            # netifd's remove method schedules completion via a uloop timer.
            i=0
            while [ -n "$(ubus list "network.interface.$net" 2>/dev/null)" ]; do
                [ "$i" -lt 8 ] || fail 'timed out removing netifd interface'; sleep 1; i=$((i+1))
            done
        fi
        ip tuntap del dev "$dev" mode tun || fail 'removing temporary link'
    fi
    [ ! -e "/sys/class/net/$dev" ] && [ -z "$(ubus list "network.interface.$net")" ] || fail 'LAN fixture still present'
    # OpenWrt's firewall hotplug handles ifup, not ifdown. Retire cached
    # zone membership only after the product has released its takeover.
    fw=$(nft list table inet fw4) || fail 'cannot inspect fw4 after detach'
    if printf '%s\n' "$fw" | grep -Fq "\"$dev\""; then
        tables=$(nft list tables) || fail 'cannot inspect takeover before fw4 reload'
        [ ! -e /sys/class/net/Meta ] && ! printf '%s\n' "$tables" | grep -Eq 'metaclash|clashforge' || fail 'takeover is still active; refusing firewall reload'
        fw4 -q reload >/dev/null 2>&1 || fail 'could not retire dynamic LAN membership'
        fw=$(nft list table inet fw4) || fail 'cannot verify fw4 rollback'
        if printf '%s\n' "$fw" | grep -Fq "\"$dev\""; then fail 'stale guest firewall membership'; fi
    fi
    rm -rf "$state"
}
case "${1:-}" in
 cleanup) cleanup; exit 0 ;;
 check) zone_ok || fail 'guest link is not dispatched into forward_lan'; exit 0 ;;
 relay-count)
    nft list chain inet fw4 input | awk '/iifname "Meta" ip saddr .* ip daddr .* tcp dport [0-9]+ ct state new counter packets [0-9]+ bytes [0-9]+ accept comment "clashforge: TUN TCP relay"/{for(i=1;i<NF;i++)if($i=="packets"){n++;v=$(i+1)}} END{if(n!=1)exit 1;print v}'
    exit $? ;;
 tun-count)
    nft list chain inet fw4 forward_lan | awk '/meta nfproto ipv4 oifname "Meta" .*accept comment "clashforge: allow forwarding into TUN device"/{for(i=1;i<NF;i++)if($i=="packets" && $(i+1)~/^[0-9]+$/){n++;v=$(i+1)}} END{if(n!=1)exit 1; print v}'
    exit $? ;;
 prepare) ;;
 *) exit 2 ;;
esac
[ ! -e "/sys/class/net/$dev" ] && [ -z "$(ubus list "network.interface.$net")" ] || fail 'existing link/network collision'
fw=$(nft list table inet fw4) || fail 'cannot inspect original fw4 state'
if printf '%s\n' "$fw" | grep -Fq "\"$dev\""; then fail 'existing firewall device reference'; fi
# Refuse overlap with existing non-default routes on this private fixture /30.
routes=$(ip -4 route show table main match 192.0.2.248/30) || fail 'cannot check fixture subnet'
case "$(printf '%s\n' "$routes" | awk 'NF && $1!="default" {print "used"}')" in '') ;; *) fail 'fixture subnet in use' ;; esac
mkdir "$state" || fail 'stale fixture state (cleanup before retry)'
trap 'cleanup' EXIT
ip tuntap add dev "$dev" mode tun || fail 'could not allocate separate client link'
cat "/sys/class/net/$dev/ifindex" >"$state/ifindex"
ip link set dev "$dev" up
# netifd advertises data.zone to fw4. This is a transient LAN attachment,
# not a firewall exception. Do this before takeover; never reload live rules.
ubus call network add_dynamic '{"name":"cfe2elan","proto":"static","device":"cflanprobe0","ipaddr":["192.0.2.249/30"],"zone":"lan","force_link":true,"delegate":false}' >/dev/null || fail 'netifd rejected dynamic LAN interface'
: >"$state/network"
i=0
until [ "$(ubus call "network.interface.$net" status | jsonfilter -e '@.data.zone')" = lan ] && ip -o -4 addr show dev "$dev" | grep -q '192\.0\.2\.249/30'; do
    [ "$i" -lt 10 ] || fail 'dynamic LAN gateway or zone missing'; sleep 1; i=$((i+1))
done
i=0
until zone_ok; do [ "$i" -lt 15 ] || fail 'normal fw4 hotplug did not attach device to LAN'; sleep 1; i=$((i+1)); done
trap - EXIT
echo 'PASS private guest link attached via netifd to production fw4 LAN zone'
