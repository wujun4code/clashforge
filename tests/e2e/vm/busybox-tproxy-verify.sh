#!/bin/sh
# Verify both real-router upgrade/runtime regressions on the OpenWrt QEMU guest:
#   1. BusyBox ip (stock OpenWrt without ip-full): preflight allows TProxy,
#      rejects TUN, and live clashforge TProxy apply + stop cleanly manages
#      nftables and policy routing using /bin/busybox ip.
#   2. Full iproute2 (ip-full): legacy beta.63/64/65 rules (proto unspec/0)
#      and new proto-boot rules are both cleaned up without leaving orphans.
set -eu
umask 077

fail() { echo "FAIL busybox-tproxy-verify: $*" >&2; exit 1; }

[ -f /etc/openwrt_release ] && grep -Eq 'QEMU|Standard PC' /sys/class/dmi/id/product_name /sys/class/dmi/id/sys_vendor \
  || fail "must run inside the OpenWrt QEMU guest"
[ -x /usr/bin/clashforge ] || fail "missing /usr/bin/clashforge"
[ -x /usr/bin/mihomo-clashforge ] || fail "missing /usr/bin/mihomo-clashforge"
[ -r /usr/share/metaclash/preflight.sh ] || fail "missing /usr/share/metaclash/preflight.sh"
/bin/busybox ip -4 rule show >/dev/null 2>&1 || fail "BusyBox ip applet unavailable"
if /bin/busybox ip -N -d -o rule show >/dev/null 2>&1; then
  fail "BusyBox ip unexpectedly accepted -N -d -o"
fi

work=$(mktemp -d /tmp/e2e-bb-tproxy.XXXXXX)
cf_pid=""
cleanup() {
  if [ -n "$cf_pid" ]; then
    kill -TERM "$cf_pid" 2>/dev/null || true
    sleep 1
    kill -9 "$cf_pid" 2>/dev/null || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Stop the installed procd instance while we run isolated daemon checks on port 17777.
/etc/init.d/clashforge stop 2>/dev/null || true
sleep 1

# Build a PATH shim exposing ONLY /bin/busybox ip in place of ip-full.
mkdir -p "$work/bb"
cat > "$work/bb/ip" <<'SH'
#!/bin/sh
exec /bin/busybox ip "$@"
SH
chmod 755 "$work/bb/ip"

# 1. Verify preflight.sh behavior under BusyBox ip:
#    - mode = "tproxy" must succeed
#    - mode = "tun" must fail closed requiring ip-full
cat > "$work/tproxy-preflight.toml" <<'TOML'
[core]
binary = "/usr/bin/mihomo-clashforge"
[network]
mode = "tproxy"
TOML
cat > "$work/tun-preflight.toml" <<'TOML'
[core]
binary = "/usr/bin/mihomo-clashforge"
[network]
mode = "tun"
TOML

PATH="$work/bb:$PATH" sh -c '. /usr/share/metaclash/preflight.sh && cf_preflight "$1"' _ "$work/tproxy-preflight.toml" \
  || fail "preflight rejected TProxy under BusyBox ip"
if PATH="$work/bb:$PATH" sh -c '. /usr/share/metaclash/preflight.sh && cf_preflight "$1"' _ "$work/tun-preflight.toml" 2>/dev/null; then
  fail "preflight unexpectedly accepted TUN under BusyBox ip"
fi
echo "PASS [BB-01] preflight.sh accepts TProxy and rejects TUN under BusyBox ip"

# 2. Run real clashforge TProxy apply + stop under BusyBox ip (simulating a
#    stock OpenWrt router upgraded from beta.63 without ip-full installed).
mkdir -p "$work/data" "$work/run"
cat > "$work/data/active_source.json" <<'JSON'
{"type":"file","filename":"test.yaml"}
JSON
cat > "$work/data/overrides.yaml" <<'YAML'
rules:
  - MATCH,DIRECT
YAML
cat > "$work/config.toml" <<TOML
[core]
binary = "/usr/bin/mihomo-clashforge"
runtime_dir = "$work/run"
data_dir = "$work/data"
max_restarts = 1
auto_start_core = true
[ports]
http = 17890
socks = 17891
mixed = 17893
redir = 17892
tproxy = 17895
dns = 17874
mihomo_api = 19090
ui = 17777
[network]
mode = "tproxy"
firewall_backend = "nftables"
apply_on_start = true
bypass_lan = true
ipv6 = true
drop_quic = true
[dns]
enable = false
dnsmasq_mode = "none"
apply_on_start = false
[security]
api_secret = ""
allow_lan = true
[log]
level = "info"
TOML

# Pre-seed a legacy beta.63 rule (no protocol tag) to verify BusyBox cleanup
# removes it cleanly on startup re-apply without duplicating rules.
/bin/busybox ip rule add fwmark 0x1a3 table 100
/bin/busybox ip route replace local default dev lo table 100

PATH="$work/bb:$PATH" /usr/bin/clashforge -config "$work/config.toml" >"$work/bb-daemon.log" 2>&1 &
cf_pid=$!

i=0
while [ "$i" -lt 25 ]; do
  if wget -q -O "$work/status.json" --timeout=2 http://127.0.0.1:17777/api/v1/status 2>/dev/null; then
    break
  fi
  sleep 1
  i=$((i + 1))
done
[ -s "$work/status.json" ] || { cat "$work/bb-daemon.log" >&2; fail "clashforge API did not start under BusyBox ip"; }
grep -q '"rules_applied":true' "$work/status.json" || { cat "$work/status.json" "$work/bb-daemon.log" >&2; fail "TProxy rules_applied != true under BusyBox ip"; }
nft list table inet metaclash >/dev/null 2>&1 || fail "nft table inet metaclash missing under BusyBox ip"
c100=$(/bin/busybox ip -4 rule show | grep -c 'fwmark 0x1a3 lookup 100' || true)
c101=$(/bin/busybox ip -4 rule show | grep -c 'fwmark 0x1a4 lookup 101' || true)
c100v6=$(/bin/busybox ip -6 rule show | grep -c 'fwmark 0x1a3 lookup 100' || true)
[ "$c100" = "1" ] && [ "$c101" = "1" ] && [ "$c100v6" = "1" ] \
  || fail "unexpected BusyBox ip rule counts (100=$c100 101=$c101 v6=$c100v6)"
echo "PASS [BB-02] TProxy (IPv4+IPv6) startup & apply succeeded under BusyBox ip"

# Graceful stop via SIGTERM must remove nft table and BusyBox policy rules/routes.
kill -TERM "$cf_pid"
i=0
while [ "$i" -lt 15 ] && kill -0 "$cf_pid" 2>/dev/null; do
  sleep 1
  i=$((i + 1))
done
cf_pid=""
if nft list table inet metaclash >/dev/null 2>&1; then
  fail "nft table inet metaclash survived BusyBox stop"
fi
if /bin/busybox ip -4 rule show | grep -qE 'fwmark 0x1a[34] lookup 10[01]'; then
  /bin/busybox ip -4 rule show >&2
  fail "BusyBox TProxy IPv4 ip rules survived stop"
fi
if /bin/busybox ip -6 rule show | grep -q 'fwmark 0x1a3 lookup 100'; then
  /bin/busybox ip -6 rule show >&2
  fail "BusyBox TProxy IPv6 ip rule survived stop"
fi
if /bin/busybox ip -4 route show table 100 | grep -q 'local default dev lo'; then
  fail "BusyBox TProxy table 100 route survived stop"
fi
if /bin/busybox ip -6 route show table 100 | grep -q 'local default dev lo'; then
  fail "BusyBox TProxy IPv6 table 100 route survived stop"
fi
if /bin/busybox ip -4 route show table 101 | grep -q 'local default dev lo'; then
  fail "BusyBox TProxy table 101 route survived stop"
fi
echo "PASS [BB-03] BusyBox TProxy graceful stop cleaned nftables, IPv4+IPv6 ip rules, and routes"

# 3. Verify ip-full cleans up BOTH legacy proto-unspec (beta.63/64/65) rules
#    and newly installed proto-boot rules without leaving orphans.
if ip -N -d -o rule show >/dev/null 2>&1; then
  ip rule add fwmark 0x1a3 table 100
  ip route replace local default dev lo table 100

  /usr/bin/clashforge -config "$work/config.toml" >"$work/full-daemon.log" 2>&1 &
  cf_pid=$!
  i=0
  while [ "$i" -lt 25 ]; do
    if wget -q -O "$work/status-full.json" --timeout=2 http://127.0.0.1:17777/api/v1/status 2>/dev/null; then
      break
    fi
    sleep 1
    i=$((i + 1))
  done
  [ -s "$work/status-full.json" ] || { cat "$work/full-daemon.log" >&2; fail "clashforge API did not start under ip-full"; }
  grep -q '"rules_applied":true' "$work/status-full.json" || { cat "$work/status-full.json" "$work/full-daemon.log" >&2; fail "TProxy rules_applied != true under ip-full"; }
  c100=$(ip -N -d -o rule show | grep -c 'fwmark 0x1a3 lookup 100' || true)
  c101=$(ip -N -d -o rule show | grep -c 'fwmark 0x1a4 lookup 101' || true)
  [ "$c100" = "1" ] && [ "$c101" = "1" ] || { ip -N -d -o rule show >&2; fail "legacy unspec rule not replaced cleanly under ip-full (100=$c100 101=$c101)"; }

  kill -TERM "$cf_pid"
  i=0
  while [ "$i" -lt 15 ] && kill -0 "$cf_pid" 2>/dev/null; do
    sleep 1
    i=$((i + 1))
  done
  cf_pid=""
  if ip -N -d -o rule show | grep -qE 'fwmark 0x1a[34] lookup 10[01]'; then
    ip -N -d -o rule show >&2
    fail "ip-full TProxy rules survived stop (proto mismatch regression)"
  fi
  echo "PASS [BB-04] ip-full replaced legacy unspec rule with proto boot and cleaned up cleanly"
fi

# Restart the installed procd service for subsequent E2E scenarios.
/etc/init.d/clashforge start
i=0
while [ "$i" -lt 30 ]; do
  wget -q -O /dev/null --timeout=2 http://127.0.0.1:7777/api/v1/status 2>/dev/null && break
  sleep 1
  i=$((i + 1))
done
wget -q -O /dev/null --timeout=2 http://127.0.0.1:7777/api/v1/status 2>/dev/null \
  || fail "installed clashforge service failed to restart after verification"
echo "PASS [BB-05] installed clashforge service restored"
