#!/bin/sh
set -e
# Offline image/package staging must never act on the build host.
[ -z "${IPKG_INSTROOT:-}" ] || exit 0
mkdir -p /etc/metaclash /var/run/metaclash

# Restore persistent data backed up by prerm (handles opkg removing /etc/metaclash on upgrade)
if [ -f /tmp/clashforge-config.bak ];      then mv /tmp/clashforge-config.bak    /etc/metaclash/config.toml;       fi
if [ -f /tmp/clashforge-ed25519.bak ] && [ -s /tmp/clashforge-ed25519.bak ]; then mv /tmp/clashforge-ed25519.bak /etc/metaclash/clashforge_ed25519; chmod 600 /etc/metaclash/clashforge_ed25519; fi
if [ -f /tmp/clashforge-nodes.bak ];       then mv /tmp/clashforge-nodes.bak     /etc/metaclash/nodes.json;         fi
if [ -f /tmp/clashforge-nodes-key.bak ];   then mv /tmp/clashforge-nodes-key.bak /etc/metaclash/nodes.key;          fi
if [ -f /tmp/clashforge-cf-config.bak ];   then mv /tmp/clashforge-cf-config.bak /etc/metaclash/cf-config.json; chmod 600 /etc/metaclash/cf-config.json; fi

# Legacy SSH key (if restored above) is migrated to /root/.ssh by the Go binary
# on first start after upgrade.

if [ ! -f /etc/metaclash/config.toml ]; then
  cat > /etc/metaclash/config.toml << 'TOML'
[core]
binary = "/usr/bin/mihomo-clashforge"
runtime_dir = "/var/run/metaclash"
data_dir = "/etc/metaclash"
max_restarts = 3
[ports]
http = 17890
socks = 17891
mixed = 17893
redir = 17892
tproxy = 17895
dns = 17874
mihomo_api = 19090
ui = 7777
[network]
mode = "none"
firewall_backend = "none"
bypass_lan = true
bypass_china = false
ipv6 = false
bypass_cidr = []
[dns]
enable = false
dnsmasq_mode = "none"
[security]
api_secret = ""
allow_lan = true
[log]
level = "warning"
file = ""
max_size_mb = 10
[update]
auto_subscription = true
subscription_interval = "6h"
auto_geoip = false
auto_geosite = false
TOML
fi

if [ ! -f /etc/metaclash/overrides.yaml ]; then
  printf '# ClashForge overrides\n' > /etc/metaclash/overrides.yaml
fi

# Fail before disturbing an existing service when configured prerequisites fail.
. /usr/share/metaclash/preflight.sh
cf_preflight /etc/metaclash/config.toml || exit 1

# Belt-and-suspenders: kill any surviving clashforge process before starting
# (handles the case where prerm couldn't reach a manually-started process)
for pid in $(ls /proc 2>/dev/null | grep '^[0-9]'); do
  cmdline=$(cat /proc/$pid/cmdline 2>/dev/null | tr '\0' ' ')
  case "$cmdline" in
    */usr/bin/clashforge*) kill -9 "$pid" 2>/dev/null || true ;;
  esac
done
rm -f /var/run/metaclash/metaclash.pid

# Warn if full iproute2 (ip-full) is unavailable. TProxy can still operate in
# BusyBox ip compatibility mode, while TUN mode strictly requires ip-full.
if ! ip -N -d -o rule show >/dev/null 2>&1; then
  if ip -4 rule show >/dev/null 2>&1; then
    echo "⚠ ClashForge: ip-full not installed — TProxy will use BusyBox ip compatibility mode; install ip-full (opkg update && opkg install ip-full) for protocol ownership and TUN mode." >&2
  else
    echo "⚠ ClashForge: iproute2 (ip-full) not available — transparent proxy (tproxy/tun) will not work." >&2
  fi
fi

# Seed bundled GeoData to data_dir on fresh install only.
# Skipped if files already exist so auto-updated versions are preserved on upgrade.
for _gf in country.mmdb GeoIP.dat GeoSite.dat; do
  if [ ! -f "/etc/metaclash/$_gf" ] && [ -f "/usr/share/metaclash/$_gf" ]; then
    cp "/usr/share/metaclash/$_gf" "/etc/metaclash/$_gf"
    echo "ClashForge: seeded $_gf from bundle"
  fi
done

# Install success is not TUN readiness; procd startup repeats the prerequisites.
/etc/init.d/clashforge enable
if ! /etc/init.d/clashforge start; then
  echo "ClashForge installed, but service start failed; inspect logread -e clashforge. Runtime takeover is NOT verified." >&2
  exit 1
fi

ROUTER_IP=$(ip -4 addr show br-lan 2>/dev/null | awk '/inet /{split($2,a,"/"); print a[1]; exit}')
[ -z "$ROUTER_IP" ] && ROUTER_IP=$(ip -4 addr show 2>/dev/null | awk '/inet /{split($2,a,"/"); if(a[1]!="127.0.0.1"){print a[1];exit}}')
[ -z "$ROUTER_IP" ] && ROUTER_IP="your-router-ip"
echo ""
echo "ClashForge installed; service start requested. Web UI: http://${ROUTER_IP}:7777 (runtime takeover not verified)"
