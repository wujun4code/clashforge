#!/bin/sh
# Router-originated IPv4 TCP; not a LAN client, explicit proxy or UDP claim.
# Resolve through the actual core, then TLS-connect to that synthetic address.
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
if [ "$mode" = tun ]; then
    ip -4 route get "$fake" | grep -Eq ' dev Meta( |$)' || fail 'synthetic destination not routed into Meta'
fi
direct=$(cat /tmp/cf-snapshot/direct-ip)
ipv4 "$direct" || fail 'invalid direct baseline'
egress=$(curl -q --proxy '' --noproxy '*' -4fsS --max-time 20 --retry 1 \
    --resolve "$name:443:$fake" "https://$name/" 2>/dev/null) || fail 'verified TLS GET to synthetic destination failed'
ipv4 "$egress" && [ "$egress" != "$direct" ] || fail 'invalid or direct egress'
echo "PASS $mode router-originated transparent IPv4 HTTPS (TLS verified, non-baseline egress)"
