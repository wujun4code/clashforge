#!/bin/sh
# Exercise the router upgrade command against a localhost release mirror. Run only
# inside the dedicated QEMU test guest; never replace system ip/opkg or remove
# a package from the persistent runner image just to manufacture first boot.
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
work=$(mktemp -d /tmp/e2e-upgrade.XXXXXX)
mirror_pid=''
cleanup() {
    if [ -n "$mirror_pid" ]; then kill "$mirror_pid" 2>/dev/null || :; wait "$mirror_pid" 2>/dev/null || :; fi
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
    fail 'running API version did not match expected package'
}
package_version() { opkg status clashforge | awk '$1 == "Version:" {print $2}'; }
policy_state() { nft list tables && ip -4 rule show && uci export dhcp; }
identity() {
    p=$(pidof clashforge) || return 1
    case "$p" in ''|*[!0-9]*) return 1 ;; esac
    awk '{print $1, $22}' "/proc/$p/stat"
}

# Exercise real version discovery, arch selection, download and package staging;
# only version.txt and the candidate IPK are served (never private logs).
command -v uhttpd >/dev/null || fail 'install test-only uhttpd in QEMU guest'
feed="$work/feed"
mkdir -p "$feed/releases/$candidate"
printf '%s\n' "$candidate" >"$feed/version.txt"
ln "$ipk" "$feed/releases/$candidate/clashforge_${candidate#v}_x86_64.ipk"
mirror=http://127.0.0.1:18781
uhttpd -f -p 127.0.0.1:18781 -h "$feed" >"$work/mirror.log" 2>&1 &
mirror_pid=$!
sleep 1
kill -0 "$mirror_pid" && [ "$(curl --noproxy '*' -fsS --max-time 3 "$mirror/version.txt")" = "$candidate" ] || fail 'loopback release mirror unavailable'

# Install the actual pinned release, not a relabelled candidate. Its postinst
# starts procd; the test does not start or repair the service after upgrade.
opkg install --force-downgrade /tmp/e2e-beta63.ipk >"$work/bootstrap.log" 2>&1 || fail 'beta.63 opkg install'
rm -f /tmp/e2e-beta63.ipk
wait_version "$old"
[ "$(package_version)" = "${old#v}" ] || fail 'wrong baseline package'
# A real, harmless, nondefault setting survives legitimate TOML reserialization.
awk '/^[[:space:]]*\[/{logsec=($0 ~ /^[[:space:]]*\[log\][[:space:]]*$/); if(logsec){seen++; print; print "max_size_mb = 37"; next}}
    logsec && /^[[:space:]]*max_size_mb[[:space:]]*=/{next}
    {print} END{if(seen>1)exit 1; if(!seen)print "\n[log]\nmax_size_mb = 37"}' /etc/metaclash/config.toml >"$work/config.fixture" || fail 'cannot mark beta.63 log setting'
cat "$work/config.fixture" > /etc/metaclash/config.toml
daemon_before=$(identity) || fail 'baseline daemon identity'
core_before=$(api | jsonfilter -e '@.data.core.pid')
case "$core_before" in ''|*[!0-9]*) fail 'baseline core PID unreadable' ;; esac
sha256sum /etc/metaclash/config.toml >"$work/config.before"
policy_state >"$work/policy.before" || fail 'could not snapshot guest routing/DNS state'

# Stock images really install the missing dependency. On a reused image the
# full binary may already be installed: only the upgrader's PATH sees the
# real BusyBox applet until its *own* successful real opkg install. Neither
# daemon/procd nor any unrelated service sees the fixture. No ip-full removal.
export E2E_ORIG_PATH="$PATH" E2E_REAL_OPKG="$(command -v opkg)" E2E_UPGRADE_DIR="$work"
mkdir "$work/bin"
/bin/busybox ip -4 route show >/dev/null || fail 'BusyBox ip applet unavailable'
if /bin/busybox ip -N -d -o rule show >/dev/null 2>&1; then fail 'BusyBox unexpectedly supports full probe'; fi
if ip -N -d -o rule show >/dev/null 2>&1; then
    echo 'Upgrade fixture: cached ip-full; masking only in upgrader PATH'
    cat >"$work/bin/ip" <<'SH'
#!/bin/sh
if [ ! -f "$E2E_UPGRADE_DIR/installed" ]; then exec /bin/busybox ip "$@"; fi
PATH=$E2E_ORIG_PATH exec ip "$@"
SH
    chmod 700 "$work/bin/ip"
else
    echo 'Upgrade fixture: guest lacks full capability; using actual guest ip'
fi
cat >"$work/bin/opkg" <<'SH'
#!/bin/sh
if [ "$*" = 'status ip-full' ] && [ ! -f "$E2E_UPGRADE_DIR/installed" ]; then exit 0; fi
if [ "$*" = 'install ip-full' ]; then
    if [ "$E2E_BLOCK_DEP" = 1 ]; then
        : >"$E2E_UPGRADE_DIR/denied"
        exit 1
    fi
    PATH=$E2E_ORIG_PATH "$E2E_REAL_OPKG" "$@" || exit "$?"
    PATH=$E2E_ORIG_PATH ip -N -d -o rule show >/dev/null || exit 1
    : >"$E2E_UPGRADE_DIR/installed"
    exit 0
fi
exec "$E2E_REAL_OPKG" "$@"
SH
chmod 700 "$work/bin/opkg"
if PATH="$work/bin:$PATH" ip -N -d -o rule show >/dev/null 2>&1; then fail 'fixture did not start with missing capability'; fi
upgrade() { E2E_BLOCK_DEP=$1 PATH="$work/bin:$PATH" sh "$ctl" upgrade --base-url "$mirror" --yes; }
if upgrade 1 >"$work/negative.log" 2>&1; then fail 'denied dependency reported success'; fi
[ -f "$work/denied" ] || fail 'failure did not reach ip-full install'
[ "$(identity)" = "$daemon_before" ] || fail 'old daemon interrupted'
[ "$(api | jsonfilter -e '@.data.core.pid')" = "$core_before" ] || fail 'old core interrupted'
[ "$(api | jsonfilter -e '@.data.metaclash.version')" = "$old" ] || fail 'old API unavailable after failure'
[ "$(package_version)" = "${old#v}" ] && sha256sum -c "$work/config.before" >/dev/null || fail 'baseline installation changed'
policy_state >"$work/policy.after" || fail 'could not read guest routing/DNS state'
[ "$(sha256sum <"$work/policy.before")" = "$(sha256sum <"$work/policy.after")" ] || fail 'old routing/DNS state changed'
echo 'PASS dependency rejection preserved running beta.63 daemon, core PID, config and package'

upgrade 0 >"$work/positive.log" 2>&1 || fail 'candidate upgrade (real opkg)'
[ -f "$work/installed" ] || fail 'upgrader did not provision ip-full'
opkg status ip-full | grep -q '^Status: .* installed$' || fail 'ip-full not installed'
ip -N -d -o rule show >/dev/null || fail 'system ip still lacks detailed numeric rules'
[ "$(package_version)" = "${candidate#v}" ] || fail 'candidate not installed'
wait_version "$candidate"
[ "$(curl --noproxy '*' -fsS --max-time 3 http://127.0.0.1:7777/api/v1/config | jsonfilter -e '@.data.log.max_size_mb')" = 37 ] || fail 'candidate did not load preserved config'
echo 'PASS candidate package and live API version; ip-full capability independently verified'
