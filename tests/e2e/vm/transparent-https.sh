#!/bin/sh
# First probe router-originated IPv4 TLS, then require a separate LAN client's
# gateway DNS and transparent TLS. This is not arbitrary UDP/IPv6 acceptance.
set -eu
fail() { echo "transparent HTTPS ($mode): $*" >&2; exit 1; }
mode=${1:-}
case "$mode" in tun|tproxy) ;; *) exit 2 ;; esac
api=http://127.0.0.1:7777
get() { curl -q --proxy '' --noproxy '*' -fsS --max-time 5 "$1"; }
port=$(get "$api/api/v1/config" | jsonfilter -e '@.data.ports.dns')
case "$port" in ''|*[!0-9]*) fail 'invalid core DNS port' ;; esac
[ "$port" -gt 0 ] && [ "$port" -le 65535 ] || fail 'invalid core DNS port'
pool=$(get "$api/api/discovery/dns-topology" | jsonfilter -e '@.data.dns.fake_ip_range')
name=api.ipify.org
answer=$(dig +short +time=3 +tries=2 @127.0.0.1 -p "$port" "$name" A) || fail 'core DNS query failed'
# Avoid a hard-coded 198.18/16: the generator can select another pool. Reject
# malformed addresses (including an error page from an egress echo service).
ipv4() { printf '%s\n' "$1" | awk -F. 'NF!=4{exit 1}{for(i=1;i<=4;i++)if($i!~/^[0-9]+$/||$i>255)exit 1} END{if(NR!=1)exit 1}'; }
fake=$(printf '%s\n' "$answer" | awk '/^[0-9.]+$/{print;exit}')
ipv4 "$fake" || fail 'no IPv4 DNS answer'
awk -v a="$fake" -v pool="$pool" 'function num(s, x,n,i,r){n=split(s,x,"[.]");if(n!=4)exit 1;for(i=1;i<=4;i++){if(x[i]!~/^[0-9]+$/||x[i]>255)exit 1;r=r*256+x[i]}return r}
BEGIN{if(split(pool,p,"/")!=2 || p[2]!~/^[0-9]+$/ || p[2]<1 || p[2]>32)exit 1;b=1;for(i=p[2];i<32;i++)b*=2;exit (int(num(a)/b)!=int(num(p[1])/b))}' || fail 'DNS answer outside active fake-IP pool'
direct=$(cat /tmp/cf-snapshot/direct-ip)
ipv4 "$direct" || fail 'invalid direct baseline'
E2E_CONTROLLER_PORT=$(get "$api/api/v1/config" | jsonfilter -e '@.data.ports.mihomo_api')
E2E_MODE=$mode
export E2E_CONTROLLER_PORT E2E_MODE
result=0
# Run both independent packet sources even when one fails. Any failed
# assertion still fails the scenario; never substitute the other path.
(
if [ "$mode" = tun ]; then
    relay_before=$(sh /tmp/e2e-lan-link.sh relay-count) || fail 'owned TUN relay counter unavailable'
    ip -4 route get "$fake" | grep -Eq ' dev Meta( |$)' || fail 'synthetic destination not routed into Meta'
fi
egress=$(curl -q --proxy '' --noproxy '*' -4fsS --max-time 20 --retry 1 \
    --resolve "$name:443:$fake" "https://$name/" 2>/dev/null) || fail "verified TLS GET to synthetic destination failed (curl=$?)"
if [ "$mode" = tun ]; then
    relay_after=$(sh /tmp/e2e-lan-link.sh relay-count) && [ "$relay_after" -gt "$relay_before" ] || fail 'router TLS did not enter the owned TUN relay'
fi
ipv4 "$egress" || fail 'echo response is not one valid IPv4 address'
# Keep the original exact curl path and controller witness. A held TLS
# socket to the same synthetic destination permits an exact controller read.
/tmp/e2e-lan-client router-witness "$fake" || fail 'router transparent flow not verified'
proxy_ip=${E2E_PROXY_NODE_IP:-}
if [ "$egress" = "$direct" ]; then
    if [ -n "$proxy_ip" ] && [ "$egress" = "$proxy_ip" ]; then
        echo "PASS $mode router-originated transparent IPv4 HTTPS (TLS verified, live controller witness confirmed; shared upstream exit)"
    else
        fail 'transparent egress equals the direct baseline'
    fi
else
    echo "PASS $mode router-originated transparent IPv4 HTTPS (TLS verified, non-baseline egress)"
fi
) || result=1
# Separate packet stack: its source address is NOT assigned to this router;
# packets enter via a netifd LAN device. No fallback to a router socket.
sh /tmp/e2e-lan-link.sh check
if [ "$mode" = tun ]; then
    before=$(sh /tmp/e2e-lan-link.sh tun-count) || fail 'owned TUN forward counter unavailable'
    relay_before=$(sh /tmp/e2e-lan-link.sh relay-count) || fail 'owned TUN relay counter unavailable'
fi
E2E_FAKE_POOL="$pool" /tmp/e2e-lan-client || result=1
if [ "$mode" = tun ]; then
    relay_after=$(sh /tmp/e2e-lan-link.sh relay-count) && [ "$relay_after" -gt "$relay_before" ] || fail 'LAN traffic did not enter the owned TUN relay'
    after=$(sh /tmp/e2e-lan-link.sh tun-count) || fail 'owned TUN forward rule disappeared'
    [ "$after" -gt "$before" ] || fail 'LAN traffic did not increment the owned Meta forward rule'
fi
exit "$result"
