#!/bin/sh

# 0. Backup persistent data so postinst can restore it after opkg removes the directory
cp /etc/metaclash/config.toml      /tmp/clashforge-config.bak      2>/dev/null || true
cp /etc/metaclash/clashforge_ed25519 /tmp/clashforge-ed25519.bak   2>/dev/null || true
cp /etc/metaclash/nodes.json       /tmp/clashforge-nodes.bak        2>/dev/null || true
cp /etc/metaclash/nodes.key        /tmp/clashforge-nodes-key.bak    2>/dev/null || true
cp /etc/metaclash/cf-config.json   /tmp/clashforge-cf-config.bak    2>/dev/null || true

# 1. Disable auto-respawn so procd won't restart after we kill
/etc/init.d/clashforge disable 2>/dev/null || true

# 2. Graceful stop via procd and wait briefly for clean DNS/netfilter release
/etc/init.d/clashforge stop 2>/dev/null || true

# 3. Wait for graceful shutdown before falling back to SIGKILL
PIDFILE=/var/run/metaclash/metaclash.pid
if [ -f "$PIDFILE" ]; then
  PID=$(cat "$PIDFILE" 2>/dev/null)
  if [ -n "$PID" ]; then
    _w=0
    while [ "$_w" -lt 5 ] && kill -0 "$PID" 2>/dev/null; do
      sleep 1
      _w=$((_w + 1))
    done
    kill -9 "$PID" 2>/dev/null || true
  fi
fi

# 4. Kill any remaining clashforge/mihomo processes by scanning /proc
# (covers manually-started processes that procd doesn't know about)
for pid in $(ls /proc 2>/dev/null | grep '^[0-9]'); do
  cmdline=$(cat /proc/$pid/cmdline 2>/dev/null | tr '\0' ' ')
  case "$cmdline" in
    */usr/bin/clashforge*)  kill -9 "$pid" 2>/dev/null || true ;;
    */usr/bin/mihomo-clashforge*) kill -9 "$pid" 2>/dev/null || true ;;
  esac
done

# 5. Remove procd service instance so it won't respawn
ubus call service delete '{"name":"clashforge"}' 2>/dev/null || true

# 6. Clean up pid files
rm -f /var/run/metaclash/metaclash.pid /var/run/metaclash/mihomo.pid
