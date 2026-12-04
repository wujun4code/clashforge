#!/bin/sh
# Exercise real in-place upgrade from pinned v0.1.0-beta.63 against a localhost
# release mirror inside the dedicated OpenWrt QEMU guest:
#   1. TUN fail-closed guard when ip-full is unavailable (must preserve running beta.63)
#   2. Non-TUN BusyBox ip compatibility fallback (the beta.64/65 regression path)
#   3. Full ip-full provisioning upgrade with config preservation & live core continuity
set -eu
umask 077
fail() { echo "upgrade regression: $*" >&2; exit 1; }
[ -f /etc/openwrt_release ] && grep -Eq 'QEMU|Standard PC' /sys/class/dmi/id/product_name /sys/class/dmi/id/sys_vendor || fail 'requires OpenWrt QEMU guest'
[ "$(id -u)" = 0 ] || fail 'requires guest root'
old=v0.1.0-beta.63
candidate=$(cat /tmp/e2e-candidate-version)
case "$candidate" in ''|*[!a-zA-Z0-9._-]*|.|..) fail 'invalid candidate version' ;; esac
[ -n "$candidate" ] && [ "${candidate#v}" != "${old#v}" ] || fail 'candidate must differ from beta.63'
ctl=/tmp/e2e-clashforgectl.sh
ipk=/tmp/clashforge.ipk
beta63=/tmp/e2e-beta63.ipk
[ -s "$ipk" ] || fail 'missing candidate IPK'
[ -s "$beta63" ] || fail 'missing pinned beta.63 IPK'
work=$(mktemp -d /tmp/e2e-upgrade.XXXXXX)
mirror_pid=''
cleanup() {
    if [ -n "$mirror_pid" ]; then kill "$mirror_pid" 2>/dev/null || :; wait "$mirror_pid" 2>/dev/null || :; fi
    rm -f "$beta63"
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

api() { curl --noproxy '*' -fsS --max-time 3 http://127.0.0.1:7777/api/v1/status 2>/dev/null; }
wait_version() {
    i=0
    while [ "$i" -lt 30 ]; do
        v=$(api | jsonfilter -e '@.data.metaclash.version') || v=''
        [ "$v" != "$1" ] || return 0
        sleep 1; i=$((i+1))
    done
    fail "running API version did not match expected package ($1)"
}
package_version() { opkg status clashforge | awk '$1 == "Version:" {print $2}'; }
policy_state() { nft list tables && ip -4 rule show && uci export dhcp; }
identity() {
    case "$1" in ''|0|*[!0-9]*) return 1 ;; esac
    [ "$(readlink "/proc/$1/exe")" = "$2" ] && kill -0 "$1" && awk 'NF>=22 && $3!="Z" {print $1, $22; ok=1} END{exit !ok}' "/proc/$1/stat"
}
core_identity() { identity "$(api | jsonfilter -e '@.data.core.pid')" /usr/bin/mihomo-clashforge; }
owns_mixed_listener() {
    pid=$1; port_hex=$(printf '%04X' "$2") || return 1
    set -- /proc/net/tcp; [ ! -r /proc/net/tcp6 ] || set -- "$@" /proc/net/tcp6
    sockets=$(awk -v p=":$port_hex" '$4=="0A" && substr($2,length($2)-4)==p {print "socket:["$10"]"}' "$@") || return 1
    [ -n "$sockets" ] || return 1
    for fd in /proc/"$pid"/fd/*; do
        link=$(readlink "$fd" 2>/dev/null) || continue
        case "$link" in socket:*) printf '%s\n' "$sockets" | grep -Fqx "$link" && return 0 ;; esac
    done
    return 1
}
service_traffic() {
    mixed=$(curl -q --noproxy '*' -fsS --max-time 3 http://127.0.0.1:7777/api/v1/config | jsonfilter -e '@.data.ports.mixed') || return 1
    case "$mixed" in ''|*[!0-9]*) return 1 ;; esac
    live=$(core_identity) || return 1
    owns_mixed_listener "${live%% *}" "$mixed" || return 1
    # A new TLS connection must CONNECT through the port of the managed core;
    # unlike the post-upgrade transparency probes, this historical fixture is
    # deliberately a DIRECT exit through a working mixed proxy.
    observed=$(curl -q --noproxy '' --proxy "http://127.0.0.1:$mixed" -4fsS --max-time 20 https://api.ipify.org/) || return 1
    [ -n "$observed" ] && [ "$observed" = "$(cat /tmp/cf-snapshot/direct-ip)" ]
}

set_network_mode() {
    target_mode=$1
    awk -v m="$target_mode" '
        /^[[:space:]]*\[/ { netsec=($0 ~ /^[[:space:]]*\[network\][[:space:]]*$/) }
        netsec && /^[[:space:]]*mode[[:space:]]*=/ { print "mode = \"" m "\""; done_mode=1; next }
        { print }
        END { if (!done_mode) { if (!netsec) print "\n[network]"; print "mode = \"" m "\"" } }
    ' /etc/metaclash/config.toml >"$work/config.mode" || fail "cannot set network mode=$target_mode"
    cat "$work/config.mode" > /etc/metaclash/config.toml
}

bootstrap_beta63() {
    /etc/init.d/clashforge stop 2>/dev/null || true
    opkg install --force-downgrade "$beta63" >"$work/bootstrap.log" 2>&1 || fail 'beta.63 opkg install'
    /etc/init.d/clashforge start >/dev/null 2>&1 || true
    wait_version "$old"
    [ "$(package_version)" = "${old#v}" ] || fail 'wrong baseline package'
    curl -q --noproxy '*' -fsS --max-time 90 -H 'Content-Type: application/json' \
        -d '{"source":{"type":"yaml","yaml":"rules:\n  - MATCH,DIRECT\n"},"dns":{"enable":false,"dnsmasq_mode":"none","apply_on_start":false},"network":{"mode":"none","firewall_backend":"none","apply_on_start":false}}' \
        http://127.0.0.1:7777/api/v1/core/apply >"$work/old-apply" || fail 'beta.63 core apply failed'
    grep -q '"success":true' "$work/old-apply" || fail 'beta.63 did not activate test source'
    awk '/^[[:space:]]*\[/{logsec=($0 ~ /^[[:space:]]*\[log\][[:space:]]*$/); if(logsec){seen++; print; print "max_size_mb = 37"; next}}
        logsec && /^[[:space:]]*max_size_mb[[:space:]]*=/{next}
        {print} END{if(seen>1)exit 1; if(!seen)print "\n[log]\nmax_size_mb = 37"}' /etc/metaclash/config.toml >"$work/config.fixture" || fail 'cannot mark beta.63 log setting'
    cat "$work/config.fixture" > /etc/metaclash/config.toml
    daemon_before=$(identity "$(pidof clashforge)" /usr/bin/clashforge) || fail 'baseline daemon identity'
    core_before=$(core_identity) || fail 'beta.63 core is not a live managed process'
    service_traffic || fail 'beta.63 mixed proxy did not carry HTTPS'
}

# Exercise real version discovery, arch selection, download and package staging;
# only version.txt and the candidate IPK are served (never private logs).
command -v uhttpd >/dev/null || fail 'install test-only uhttpd in QEMU guest'
feed="$work/feed"
mkdir -p "$feed/releases/$candidate"
printf '%s\n' "$candidate" >"$feed/version.txt"
ln "$ipk" "$feed/releases/$candidate/clashforge_${candidate#v}_x86_64.ipk"
mirror=http://127.0.0.1:18781
chmod 644 "$feed/version.txt" "$ipk"
uhttpd -f -D -S -p 127.0.0.1:18781 -h "$feed" >"$work/mirror.log" 2>&1 &
mirror_pid=$!
sleep 1
kill -0 "$mirror_pid" && [ "$(curl --noproxy '*' -fsS --max-time 3 "$mirror/version.txt")" = "$candidate" ] || fail 'loopback release mirror unavailable'

# Mask ip/opkg ONLY in the upgrader's PATH so we test BusyBox ip + ip-full
# provisioning cleanly without removing ip-full from the guest.
export E2E_ORIG_PATH="$PATH" E2E_REAL_OPKG="$(command -v opkg)" E2E_UPGRADE_DIR="$work"
mkdir "$work/bin"
/bin/busybox ip -4 route show >/dev/null || fail 'BusyBox ip applet unavailable'
if /bin/busybox ip -N -d -o rule show >/dev/null 2>&1; then fail 'BusyBox unexpectedly supports full probe'; fi
cat >"$work/bin/ip" <<'SH'
#!/bin/sh
if [ ! -f "$E2E_UPGRADE_DIR/installed" ]; then exec /bin/busybox ip "$@"; fi
PATH=$E2E_ORIG_PATH exec ip "$@"
SH
chmod 700 "$work/bin/ip"
cat >"$work/bin/opkg" <<'SH'
#!/bin/sh
if [ "$*" = 'status ip-full' ] && [ ! -f "$E2E_UPGRADE_DIR/installed" ]; then exit 0; fi
if [ "$1" = 'install' ]; then
    for arg in "$@"; do
        if [ "$arg" = 'ip-full' ]; then
            if [ "$E2E_BLOCK_DEP" = 1 ]; then
                : >"$E2E_UPGRADE_DIR/denied"
                exit 1
            fi
            PATH=$E2E_ORIG_PATH "$E2E_REAL_OPKG" "$@" || exit "$?"
            PATH=$E2E_ORIG_PATH ip -N -d -o rule show >/dev/null || exit 1
            : >"$E2E_UPGRADE_DIR/installed"
            exit 0
        fi
    done
fi
exec "$E2E_REAL_OPKG" "$@"
SH
chmod 700 "$work/bin/opkg"

upgrade() { E2E_BLOCK_DEP=$1 PATH="$work/bin:$PATH" sh "$ctl" upgrade --base-url "$mirror" --yes; }

# ── Test 1: TUN fail-closed guard when ip-full is unavailable ────────────────
bootstrap_beta63
set_network_mode tun
sha256sum /etc/metaclash/config.toml >"$work/config.before"
policy_state >"$work/policy.before" || fail 'could not snapshot guest routing/DNS state'
if PATH="$work/bin:$PATH" ip -N -d -o rule show >/dev/null 2>&1; then fail 'fixture did not start with BusyBox ip'; fi
if upgrade 1 >"$work/tun-denied.log" 2>&1; then fail 'TUN upgrade unexpectedly succeeded without ip-full'; fi
[ -f "$work/denied" ] || fail 'TUN failure did not attempt ip-full install'
[ "$(identity "$(pidof clashforge)" /usr/bin/clashforge)" = "$daemon_before" ] || fail 'old daemon interrupted by TUN guard'
[ "$(core_identity)" = "$core_before" ] || fail 'old core interrupted by TUN guard'
service_traffic || fail 'beta.63 mixed proxy lost HTTPS after TUN guard abort'
[ "$(api | jsonfilter -e '@.data.metaclash.version')" = "$old" ] || fail 'old API unavailable after TUN guard abort'
[ "$(package_version)" = "${old#v}" ] && sha256sum -c "$work/config.before" >/dev/null || fail 'baseline installation changed after TUN guard abort'
policy_state >"$work/policy.after" || fail 'could not read guest routing/DNS state'
[ "$(sha256sum <"$work/policy.before")" = "$(sha256sum <"$work/policy.after")" ] || fail 'old routing/DNS state changed after TUN guard abort'
echo 'PASS [1/3] TUN fail-closed guard preserved running beta.63 daemon, core PID, config and package'

# ── Test 2: Non-TUN BusyBox ip compat upgrade (--nodeps fallback) ────────────
rm -f "$work/denied" "$work/installed"
set_network_mode none
upgrade 1 >"$work/busybox-compat.log" 2>&1 || { cat "$work/busybox-compat.log" >&2; fail 'BusyBox compat upgrade failed'; }
[ -f "$work/denied" ] || fail 'BusyBox compat path did not attempt ip-full install first'
[ ! -f "$work/installed" ] || fail 'BusyBox compat path unexpectedly installed ip-full'
[ "$(package_version)" = "${candidate#v}" ] || fail 'candidate not installed in BusyBox compat upgrade'
wait_version "$candidate"
core_identity >/dev/null && service_traffic || fail 'BusyBox compat upgraded core did not resume HTTPS'
[ "$(curl --noproxy '*' -fsS --max-time 3 http://127.0.0.1:7777/api/v1/config | jsonfilter -e '@.data.log.max_size_mb')" = 37 ] || fail 'BusyBox compat upgrade lost preserved config'
echo 'PASS [2/3] BusyBox ip compat upgrade succeeded via --nodeps, preserved config and resumed HTTPS'

# ── Test 3: Full ip-full provisioning upgrade ────────────────────────────────
rm -f "$work/denied" "$work/installed"
bootstrap_beta63
upgrade 0 >"$work/full-upgrade.log" 2>&1 || { cat "$work/full-upgrade.log" >&2; fail 'candidate upgrade (real opkg ip-full)'; }
[ -f "$work/installed" ] || fail 'upgrader did not provision ip-full'
opkg status ip-full | grep -q '^Status: .* installed$' || fail 'ip-full not installed'
ip -N -d -o rule show >/dev/null || fail 'system ip still lacks detailed numeric rules'
[ "$(package_version)" = "${candidate#v}" ] || fail 'candidate not installed'
wait_version "$candidate"
core_identity >/dev/null && service_traffic || fail 'upgraded managed core did not resume HTTPS'
[ "$(curl --noproxy '*' -fsS --max-time 3 http://127.0.0.1:7777/api/v1/config | jsonfilter -e '@.data.log.max_size_mb')" = 37 ] || fail 'candidate did not load preserved config'
echo 'PASS [3/3] Full ip-full upgrade verified: candidate live, config preserved, ip-full capability confirmed'
