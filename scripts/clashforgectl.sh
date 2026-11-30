#!/bin/sh
# clashforgectl — ClashForge Unified Control Script
#
# ── OpenWrt local usage ──────────────────────────────────────────────────────
#   clashforgectl status
#   clashforgectl stop
#   clashforgectl reset [--start]
#   clashforgectl upgrade [--version <tag|latest>] [--mirror <url>] [--base-url <url>] [--purge]
#   clashforgectl uninstall [--keep-config]
#   clashforgectl diag [--output <path>] [--stdout] [--redact]
#
# ── Remote usage (via clashforgectl.ps1 / clashforgectl) ────────────────────
#   Invoked by the wrapper scripts; not meant to be called directly over SSH.
#
# Common options:
#   --yes          Skip confirmation prompts
#   --verbose      Extra detail
#   --dry-run      Print planned actions without mutating state
#   --help         Show help

set -e

REPO="wujun4code/clashforge"
R2_BASE="https://dl.wei1xuan.com"

# ── defaults ──────────────────────────────────────────────────────────────────
CLASHFORGE_VERSION="latest"
PURGE=0
MIRROR=""
BASE_URL=""
LOCAL_IPK=""
KEEP_CONFIG=0
PURGE_ALL=0
AUTO_START=0
DIAG_OUTPUT="/tmp/cf-diag.txt"
DIAG_STDOUT=0
DIAG_REDACT=0
YES=0
VERBOSE=0
DRY_RUN=0
SUBCOMMAND=""
KILL_OPENCLASH=0
PROXY_URL=""

# netdiag defaults
NETDIAG_API="http://127.0.0.1:7777/api/v1"
NETDIAG_DIR="/tmp/clashforge-diag"

# ── helpers ───────────────────────────────────────────────────────────────────
log()  { printf "[clashforge] %s\n"      "$*" >&2; }
ok()   { printf "[clashforge] OK  %s\n"  "$*" >&2; }
warn() { printf "[clashforge] WARN %s\n" "$*" >&2; }
die()  { printf "[clashforge] ERROR %s\n" "$*" >&2; exit 1; }
step() { printf "\n[clashforge] ── %s\n" "$*" >&2; }

# ── usage ─────────────────────────────────────────────────────────────────────
usage() {
  cat <<'EOF'
clashforgectl — ClashForge Unified Control Script

Usage: clashforgectl <subcommand> [options]

Subcommands:
  status                     Show current ClashForge state (read-only)
  stop                       Stop all services and fully exit takeover mode
  reset [--start]            Reset to first-install state (keeps installed package)
  upgrade                    Upgrade to latest or specified version
  check                      Quick connectivity & egress IP check (lightweight)
  uninstall [--keep-config]  Completely remove ClashForge from the router
  diag                       Collect full diagnostic report
  openclash [--kill]         Scan for OpenClash processes/services; optionally kill them
  compat                     Pre-install compatibility check
  flush-dns                  Flush dnsmasq DNS cache (and Mihomo fake-ip cache if core is running)
  netdiag                    Full local network diagnostic suite (run directly on the router)

Common options:
  --yes, -y                  Skip confirmation prompts
  --verbose, -v              Extra detail
  --dry-run                  Print planned actions only (no mutations)
  --help, -h                 Show this help

Options for upgrade:
  --version <tag|latest>     Version to install (default: latest)
  --mirror <url>             Force a GitHub proxy mirror
  --base-url <url>           Custom release base URL (e.g. Cloudflare R2)
  --purge                    Full cleanup before install (wipes config)
  --local-ipk <path>         Use a pre-uploaded IPK on the router (skip download)

Options for reset:
  --start                    Start ClashForge after reset

Options for uninstall:
  --keep-config              Preserve /etc/metaclash (subscriptions, overrides)

Options for diag:
  --output <path>            Report output path (default: /tmp/cf-diag.txt)
  --stdout                   Also print report to stdout while writing to file
  --redact                   Best-effort masking of sensitive values in report

Options for openclash:
  --kill                     Stop service and kill all detected OpenClash processes
EOF
}

# ── argument parsing ──────────────────────────────────────────────────────────
[ $# -eq 0 ] && usage && exit 0

SUBCOMMAND="$1"; shift

while [ $# -gt 0 ]; do
  case "$1" in
    --version)     [ -n "${2:-}" ] || die "--version requires a value"; CLASHFORGE_VERSION="$2"; shift 2 ;;
    --mirror)      [ -n "${2:-}" ] || die "--mirror requires a value";  MIRROR="$2"; shift 2 ;;
    --base-url)    [ -n "${2:-}" ] || die "--base-url requires a value"; BASE_URL="${2%/}"; shift 2 ;;
    --output)      [ -n "${2:-}" ] || die "--output requires a value";  DIAG_OUTPUT="$2"; shift 2 ;;
    --purge)       PURGE=1; shift ;;
    --local-ipk)   [ -n "${2:-}" ] || die "--local-ipk requires a path"; LOCAL_IPK="$2"; shift 2 ;;
    --keep-config) KEEP_CONFIG=1; shift ;;
    --purge-all)   PURGE_ALL=1;   shift ;;
    --start)       AUTO_START=1; shift ;;
    --stdout)      DIAG_STDOUT=1; shift ;;
    --redact)      DIAG_REDACT=1; shift ;;
    --kill)        KILL_OPENCLASH=1; shift ;;
    --proxy-url)   [ -n "${2:-}" ] || die "--proxy-url requires a value"; PROXY_URL="$2"; shift 2 ;;
    --yes|-y)      YES=1; shift ;;
    --verbose|-v)  VERBOSE=1; shift ;;
    --dry-run)     DRY_RUN=1; shift ;;
    --help|-h)     usage; exit 0 ;;
    *) die "Unknown option: $1  (run with --help for usage)" ;;
  esac
done

# ── dry-run guard ─────────────────────────────────────────────────────────────
run_cmd() {
  if [ "$DRY_RUN" = "1" ]; then
    printf "[dry-run] %s\n" "$*" >&2
  else
    eval "$@"
  fi
}

# ── architecture detection ────────────────────────────────────────────────────
# Maps uname -m output to OpenWrt IPK architecture labels.
detect_ipk_arch() {
  _machine=$(uname -m 2>/dev/null || echo "unknown")
  case "$_machine" in
    x86_64|amd64)
      echo "x86_64" ;;
    aarch64|arm64)
      # Cortex-A53 CPU part 0xd03 is extremely common: RPi3, MT7981, MT7986...
      _cpu_part=$(grep -m1 "CPU part" /proc/cpuinfo 2>/dev/null | awk '{print tolower($NF)}')
      if [ "$_cpu_part" = "0xd03" ]; then
        echo "aarch64_cortex-a53"
      else
        echo "aarch64_generic"
      fi ;;
    armv7*|armhf)
      die "ARMv7 is not supported. Open an issue at https://github.com/${REPO}/issues" ;;
    *)
      die "Unsupported architecture: $_machine (supported: x86_64, aarch64)" ;;
  esac
}

# ── mirror / download helpers ─────────────────────────────────────────────────
GH_PROXIES="https://ghproxy.com https://mirror.ghproxy.com https://ghfast.top https://github.moeyy.xyz"

_fetch_text() {
  _url="$1"
  if command -v wget >/dev/null 2>&1; then
    if [ -n "$PROXY_URL" ]; then
      http_proxy="$PROXY_URL" https_proxy="$PROXY_URL" \
        wget --timeout=10 -qO- --user-agent="clashforgectl/1.0" "$_url" 2>/dev/null
    else
      wget --timeout=10 -qO- --user-agent="clashforgectl/1.0" "$_url" 2>/dev/null
    fi
  elif command -v curl >/dev/null 2>&1; then
    if [ -n "$PROXY_URL" ]; then
      curl -fsSL --connect-timeout 10 --max-time 15 \
        --proxy "$PROXY_URL" -A "clashforgectl/1.0" "$_url" 2>/dev/null
    else
      curl -fsSL --connect-timeout 10 --max-time 15 -A "clashforgectl/1.0" "$_url" 2>/dev/null
    fi
  fi
}

_fetch_file() {
  _url="$1"; _dest="$2"
  if command -v wget >/dev/null 2>&1; then
    if [ -n "$PROXY_URL" ]; then
      http_proxy="$PROXY_URL" https_proxy="$PROXY_URL" \
        wget --timeout=30 -qO "$_dest" --user-agent="clashforgectl/1.0" "$_url" 2>/dev/null
    else
      wget --timeout=30 -qO "$_dest" --user-agent="clashforgectl/1.0" "$_url" 2>/dev/null
    fi
  elif command -v curl >/dev/null 2>&1; then
    if [ -n "$PROXY_URL" ]; then
      curl -fsSL --connect-timeout 15 --max-time 300 \
        --proxy "$PROXY_URL" -A "clashforgectl/1.0" -o "$_dest" "$_url" 2>/dev/null
    else
      curl -fsSL --connect-timeout 15 --max-time 300 -A "clashforgectl/1.0" -o "$_dest" "$_url" 2>/dev/null
    fi
  else
    return 1
  fi
}

# Extract all tag_names from a releases JSON array, one per line, in order.
_tags_from_json() {
  awk -F'"tag_name":"' 'NF>1{for(i=2;i<=NF;i++){split($i,a,"\""); if(a[1]!="") print a[1]}}'
}

# Return the first tag from a JSON releases list that has the given IPK asset name
# in its assets array. Uses only portable awk + string matching on the raw JSON.
_find_tag_with_ipk_asset() {
  _ipk_asset="$1"
  awk -v asset="$_ipk_asset" '
    BEGIN { in_assets=0; cur_tag=""; found=0 }
    /"tag_name":/ {
      match($0, /"tag_name":"([^"]+)"/, m)
      if (RSTART > 0) {
        split(substr($0, RSTART), a, "\"")
        cur_tag=a[4]
      }
    }
    /"assets":/ { in_assets=1 }
    in_assets && index($0, "\"name\":\"" asset "\"") > 0 {
      print cur_tag
      found=1
      exit
    }
    /^\]/ { in_assets=0 }
    END { if (!found) exit 1 }
  '
}

# Reject HTML and truncated gzip downloads before invoking opkg.
_is_valid_gzip() {
  # Minimal OpenWrt BusyBox images need not ship od.
  gunzip -t < "$1" 2>/dev/null
}

resolve_version() {
  if [ "$CLASHFORGE_VERSION" != "latest" ]; then
    TAG="$CLASHFORGE_VERSION"
    return 0
  fi

  # Arch must be known before we can check asset names.
  # Detect it now if not already set by download_ipk.
  [ -n "${IPK_ARCH:-}" ] || IPK_ARCH=$(detect_ipk_arch)

  log "Resolving latest release version..."
  TAG=""

  # Default source is the R2 mirror (dl.wei1xuan.com/version.txt) — a single
  # fast request reachable without a proxy from mainland China, unlike
  # api.github.com. An explicit --base-url override takes that source
  # instead. Only falls back to walking the GitHub releases API (newest
  # first, picking the release that actually has the IPK asset for this
  # arch) if the R2/override lookup fails outright.
  if [ -n "$BASE_URL" ]; then
    TAG="$(_fetch_text "${BASE_URL}/version.txt" || true)"
    [ -n "$TAG" ] || die "Failed to resolve latest version from --base-url ${BASE_URL}/version.txt"
    ok "Resolved via ${BASE_URL}: ${TAG}"
    return 0
  fi

  TAG="$(_fetch_text "${R2_BASE}/version.txt" || true)"
  if [ -n "$TAG" ]; then
    ok "Resolved via R2: ${TAG}"
    return 0
  fi

  log "R2 version lookup failed, falling back to GitHub API..."
  _api_path="repos/${REPO}/releases?per_page=50"
  _json=""

  if [ -n "$MIRROR" ]; then
    _json="$(_fetch_text "${MIRROR}/https://api.github.com/${_api_path}" || true)"
  else
    _json="$(_fetch_text "https://api.github.com/${_api_path}" || true)"
    if [ -z "$_json" ]; then
      for _proxy in $GH_PROXIES; do
        _json="$(_fetch_text "${_proxy}/https://api.github.com/${_api_path}" || true)"
        [ -n "$_json" ] && { log "Releases fetched via mirror: $_proxy"; break; }
      done
    fi
  fi

  # Walk releases newest-first; pick the first one that has the IPK asset.
  if [ -n "$_json" ]; then
    _ipk_prefix="clashforge_"
    _ipk_name="${_ipk_prefix}PLACEHOLDER_${IPK_ARCH}.ipk"
    # Build target asset name for each candidate tag and check the JSON.
    for _candidate in $(printf '%s' "$_json" | _tags_from_json); do
      _pkgver="${_candidate#v}"
      _asset_name="clashforge_${_pkgver}_${IPK_ARCH}.ipk"
      if printf '%s' "$_json" | grep -qF "\"name\":\"${_asset_name}\""; then
        TAG="$_candidate"
        break
      fi
    done
  fi

  [ -n "$TAG" ] || die "Could not find a published release with an IPK for ${IPK_ARCH}. Use: clashforgectl upgrade --version <tag>"
}

download_ipk() {
  # Detect arch before resolve_version so it can filter by asset name.
  IPK_ARCH=$(detect_ipk_arch)
  resolve_version
  case "$TAG" in ''|*[!A-Za-z0-9._-]*|.|..) die "Invalid release tag" ;; esac
  PKG_VER="${TAG#v}"
  IPK_NAME="clashforge_${PKG_VER}_${IPK_ARCH}.ipk"
  GH_URL="https://github.com/${REPO}/releases/download/${TAG}/${IPK_NAME}"
  TMP_IPK="$_upgrade_dir/${IPK_NAME}"

  log "Version : $TAG"
  log "Package : $IPK_NAME"

  # Custom base URL (explicit override — always wins outright)
  if [ -n "$BASE_URL" ]; then
    _url="${BASE_URL}/releases/${TAG}/${IPK_NAME}"
    log "Downloading from custom base URL: $BASE_URL"
    _fetch_file "$_url" "$TMP_IPK" && [ -s "$TMP_IPK" ] \
      || die "Download failed from base URL: $_url"
  else
    # Default priority: R2 mirror (reachable in mainland China without a
    # proxy) → direct GitHub → an explicit --mirror or the built-in GitHub
    # reverse-proxy list as the last-resort fallback.
    _dl_ok=0
    _r2_url="${R2_BASE}/releases/${TAG}/${IPK_NAME}"
    log "Downloading from R2 mirror..."
    if _fetch_file "$_r2_url" "$TMP_IPK" && [ -s "$TMP_IPK" ]; then
      ok "Downloaded from R2 ($_r2_url)"
      _dl_ok=1
    else
      rm -f "$TMP_IPK"
      log "R2 download failed, trying GitHub directly..."
    fi

    if [ "$_dl_ok" -eq 0 ] && _fetch_file "$GH_URL" "$TMP_IPK" && [ -s "$TMP_IPK" ]; then
      ok "Downloaded from GitHub"
      _dl_ok=1
    elif [ "$_dl_ok" -eq 0 ]; then
      rm -f "$TMP_IPK"
      log "Direct GitHub download failed, trying mirrors..."
    fi

    if [ "$_dl_ok" -eq 0 ] && [ -n "$MIRROR" ]; then
      _url="${MIRROR}/${GH_URL}"
      log "Trying mirror: $MIRROR"
      if _fetch_file "$_url" "$TMP_IPK" && [ -s "$TMP_IPK" ]; then
        ok "Downloaded via mirror $MIRROR"
        _dl_ok=1
      else
        rm -f "$TMP_IPK"
        log "Mirror $MIRROR failed"
      fi
    fi

    if [ "$_dl_ok" -eq 0 ]; then
      for _proxy in $GH_PROXIES; do
        log "Trying mirror: $_proxy"
        if _fetch_file "${_proxy}/${GH_URL}" "$TMP_IPK" && [ -s "$TMP_IPK" ]; then
          ok "Downloaded via $_proxy"
          _dl_ok=1
          break
        fi
        rm -f "$TMP_IPK"
      done
    fi

    [ "$_dl_ok" -eq 1 ] \
      || die "Download failed from all sources. Try: clashforgectl upgrade --mirror https://ghproxy.com  or  --base-url <your-cdn>"
  fi

  # Validate: some mirrors return HTTP 200 with an HTML error body.
  # A valid IPK is a gzip archive (magic bytes 0x1f 0x8b).
  if ! _is_valid_gzip "$TMP_IPK"; then
    rm -f "$TMP_IPK"
    die "Downloaded file is not a valid gzip archive (HTML error page from mirror?). URL: $GH_URL"
  fi

  ok "Downloaded to $TMP_IPK"
}

# ══════════════════════════════════════════════════════════════════════════════
# restore_system_state — canonical network/service restore
#
# ORDER is deliberate (see design doc):
#   1. DNS restore FIRST  — dnsmasq back on :53 before redirect tables removed
#   2. nftables metaclash — remove tproxy + dns_redirect chains
#   3. nftables dnsmasq   — remove HIJACK table injected by dnsmasq on restart
#   4. Policy routing     — flush fwmark rules and route tables
#   5. Kill processes LAST — avoids racing the service's own SIGTERM handler
# ══════════════════════════════════════════════════════════════════════════════
restore_system_state() {
  # Quick-exit if there is nothing to restore
  _cf_running=0
  pgrep -f "/usr/bin/clashforge" >/dev/null 2>&1        && _cf_running=1
  pgrep -f "/usr/bin/mihomo-clashforge" >/dev/null 2>&1 && _cf_running=1
  nft list table inet metaclash >/dev/null 2>&1          && _cf_running=1

  if [ "$_cf_running" = "0" ]; then
    log "Nothing running — skipping system restore"
    return 0
  fi

  log "Restoring system state..."

  # ── 1. Restore dnsmasq DNS config ──────────────────────────────────────────
  step "[1/5] Restoring dnsmasq via UCI..."
  if command -v uci >/dev/null 2>&1; then
    uci -q delete dhcp.@dnsmasq[0].port     || true   # replace mode: port=0 override
    uci -q delete dhcp.@dnsmasq[0].server   || true   # upstream mode: server= override
    uci -q delete dhcp.@dnsmasq[0].noresolv || true   # upstream mode: noresolv= flag
    uci commit dhcp 2>/dev/null             || true
    ok "UCI dhcp.@dnsmasq[0] overrides removed"
  fi
  rm -f /etc/dnsmasq.d/clashforge.conf     2>/dev/null || true
  rm -f /var/etc/dnsmasq.d/clashforge.conf 2>/dev/null || true
  /etc/init.d/dnsmasq restart 2>/dev/null  || true
  ok "dnsmasq restarted (port 53 restored)"

  # ── 2. Remove nftables table inet metaclash ────────────────────────────────
  step "[2/5] Removing nftables table inet metaclash..."
  if nft list table inet metaclash >/dev/null 2>&1; then
    if nft delete table inet metaclash 2>/dev/null; then
      ok "table inet metaclash deleted"
    else
      warn "Whole-table delete failed — trying chain-by-chain cleanup..."
      for _chain in dns_redirect tproxy_prerouting; do
        nft flush  chain inet metaclash "$_chain" 2>/dev/null || true
        nft delete chain inet metaclash "$_chain" 2>/dev/null || true
      done
      nft delete table inet metaclash 2>/dev/null \
        && ok "table inet metaclash deleted (second attempt)" \
        || warn "table inet metaclash still present — manual cleanup may be needed"
    fi
  else
    ok "table inet metaclash not present, skipping"
  fi

  # ── 3. Remove nftables table inet dnsmasq (HIJACK) ────────────────────────
  # dnsmasq re-injects this table on every restart (priority dstnat-5).
  # While port=0, the :53 redirect hits nothing and breaks DNS.
  step "[3/5] Removing nftables table inet dnsmasq (HIJACK)..."
  if nft list table inet dnsmasq >/dev/null 2>&1; then
    nft delete table inet dnsmasq 2>/dev/null \
      && ok "table inet dnsmasq (HIJACK) deleted" \
      || warn "Failed to delete table inet dnsmasq"
  else
    ok "table inet dnsmasq not present, skipping"
  fi

  # ── 4. Clean up policy routing rules and route tables ─────────────────────
  step "[4/5] Cleaning policy routing (fwmark 0x1a3/0x1a4)..."

  _removed=0
  while ip rule del fwmark 0x1a3 table 100 2>/dev/null; do _removed=$((_removed+1)); done
  [ "$_removed" -gt 0 ] && ok "Removed $_removed IPv4 ip rule(s) fwmark 0x1a3" \
                         || ok "No IPv4 ip rules fwmark 0x1a3 to remove"
  ip route flush table 100 2>/dev/null || true

  _removed6=0
  while ip -6 rule del fwmark 0x1a3 table 100 2>/dev/null; do _removed6=$((_removed6+1)); done
  [ "$_removed6" -gt 0 ] && ok "Removed $_removed6 IPv6 ip rule(s) fwmark 0x1a3" \
                           || ok "No IPv6 ip rules fwmark 0x1a3 to remove"
  ip -6 route flush table 100 2>/dev/null || true

  _removed_out=0
  while ip rule del fwmark 0x1a4 table 101 2>/dev/null; do _removed_out=$((_removed_out+1)); done
  [ "$_removed_out" -gt 0 ] && ok "Removed $_removed_out output tproxy rule(s) fwmark 0x1a4" \
                             || ok "No output tproxy rules fwmark 0x1a4 to remove"
  ip route flush table 101 2>/dev/null || true

  # ── 5. Stop service and kill remaining processes ───────────────────────────
  step "[5/5] Stopping clashforge service and processes..."
  /etc/init.d/clashforge stop 2>/dev/null || true
  sleep 1

  for _name in clashforge mihomo-clashforge; do
    _pids=$(pgrep -f "/usr/bin/$_name" 2>/dev/null || true)
    if [ -n "$_pids" ]; then
      # shellcheck disable=SC2086
      kill $_pids 2>/dev/null || true
      sleep 1
      _pids=$(pgrep -f "/usr/bin/$_name" 2>/dev/null || true)
      # shellcheck disable=SC2086
      [ -n "$_pids" ] && kill -9 $_pids 2>/dev/null || true
      ok "$_name stopped"
    fi
  done

  ok "System state restored"
}

# ── final verification summary ────────────────────────────────────────────────
print_state_summary() {
  echo "" >&2
  log "── Verification Summary ──"

  # Processes
  _procs=$(pgrep -f "clashforge\|mihomo-clashforge" 2>/dev/null || true)
  if [ -n "$_procs" ]; then
    warn "Remaining processes: $_procs"
  else
    ok "Processes: none running"
  fi

  # nftables
  if nft list table inet metaclash >/dev/null 2>&1; then
    warn "nftables table inet metaclash: still present"
  else
    ok "nftables table inet metaclash: cleared"
  fi

  # Policy routing
  if ip rule show 2>/dev/null | grep -q "fwmark 0x1a3"; then
    warn "ip rule fwmark 0x1a3: still present"
  else
    ok "ip rule fwmark 0x1a3: cleared"
  fi

  # DNS port 53
  if netstat -lnup 2>/dev/null | grep -q ':53 ' || \
     ss    -lnup 2>/dev/null | grep -q ':53 '; then
    ok "DNS port 53: listening"
  else
    warn "DNS port 53: not detected (dnsmasq may still be starting)"
  fi
}

# ══════════════════════════════════════════════════════════════════════════════
# SUBCOMMAND: status
# ══════════════════════════════════════════════════════════════════════════════
cmd_status() {
  log "ClashForge Status"
  echo "" >&2

  # Installed package
  if command -v opkg >/dev/null 2>&1 && opkg status clashforge 2>/dev/null | grep -q "^Package:"; then
    _ver=$(opkg status clashforge 2>/dev/null | awk '/^Version:/{print $2}')
    ok "Package: installed ($_ver)"
  else
    warn "Package: not installed"
  fi

  # init.d
  if [ -f /etc/init.d/clashforge ]; then
    _enabled=$(/etc/init.d/clashforge enabled 2>/dev/null && echo "enabled" || echo "disabled")
    ok "Init script: present ($_enabled)"
  else
    warn "Init script: /etc/init.d/clashforge not found"
  fi

  # Processes
  for _name in clashforge mihomo-clashforge; do
    _pids=$(pgrep -f "/usr/bin/$_name" 2>/dev/null || true)
    if [ -n "$_pids" ]; then
      ok "Process $_name: running (PID $_pids)"
    else
      warn "Process $_name: not running"
    fi
  done

  # nftables takeover state
  if nft list table inet metaclash >/dev/null 2>&1; then
    ok "nftables table inet metaclash: present (takeover active)"
  else
    warn "nftables table inet metaclash: not present (takeover inactive)"
  fi

  if nft list table inet dnsmasq >/dev/null 2>&1; then
    warn "nftables table inet dnsmasq: present (HIJACK table visible)"
  else
    ok "nftables table inet dnsmasq: not present"
  fi

  # Policy routing
  if ip rule show 2>/dev/null | grep -q "fwmark 0x1a3"; then
    ok "Policy routing fwmark 0x1a3: present"
  else
    warn "Policy routing fwmark 0x1a3: not present"
  fi

  # DNS port 53
  if netstat -lnup 2>/dev/null | grep -q ':53 ' || \
     ss    -lnup 2>/dev/null | grep -q ':53 '; then
    ok "DNS port 53: listening"
  else
    warn "DNS port 53: not detected"
  fi

  # Web UI port 7777
  if netstat -lntp 2>/dev/null | grep -q ':7777 ' || \
     ss    -lntp 2>/dev/null | grep -q ':7777 '; then
    ok "Web UI port 7777: listening"
  else
    warn "Web UI port 7777: not listening"
  fi

  echo "" >&2
}

# ══════════════════════════════════════════════════════════════════════════════
# SUBCOMMAND: stop
# ══════════════════════════════════════════════════════════════════════════════
cmd_stop() {
  log "Stopping ClashForge and exiting takeover mode..."
  restore_system_state
  print_state_summary
  ok "Done."
}

# ══════════════════════════════════════════════════════════════════════════════
# SUBCOMMAND: reset
# ══════════════════════════════════════════════════════════════════════════════
cmd_reset() {
  log "Resetting ClashForge to first-install state (package kept, all data wiped)..."

  if [ "$YES" != "1" ]; then
    printf "[clashforge] This will wipe all subscriptions, rules, overrides, and caches. Continue? [y/N] "
    read -r _reply
    case "$_reply" in
      y|Y|yes|YES) ;;
      *) log "Aborted."; exit 0 ;;
    esac
  fi

  # Reject redirected persistent roots before restore or any filesystem changes.
  # Check the roots themselves, not normal system parent links (e.g. /var).
  for _dir in /etc/metaclash /usr/share/metaclash; do
    [ ! -L "$_dir" ] || die "Persistent data root is a symlink: $_dir; reset cancelled"
  done

  # Discover ownership before deleting anything. opkg may no-op a same-version
  # install, so reset must leave every installed support asset intact itself.
  _package_files=$(opkg files clashforge) || die "Cannot read installed package file list; reset cancelled"
  [ -n "$_package_files" ] || die "Empty package file list; reset cancelled"
  if printf '%s\n' "$_package_files" | grep -Fxq '/usr/share/metaclash/preflight.sh'; then
    [ -f /usr/share/metaclash/preflight.sh ] && [ -r /usr/share/metaclash/preflight.sh ] \
      || die "Packaged preflight helper is missing or unreadable; reset cancelled"
  elif [ "$SUBCOMMAND" = upgrade ] && [ "$PURGE" = 1 ] &&
       package_installed clashforge && printf '%s\n' "$_status" | grep -Fxq 'Version: 0.1.0-beta.63'; then
    # The published beta.63 IPK predates preflight.sh. Verify its own layout
    # (including every package asset under the directories reset will clean).
    for _owned in /etc/init.d/clashforge /usr/bin/clashforge /usr/bin/mihomo-clashforge \
                  /usr/share/metaclash/country.mmdb /usr/share/metaclash/GeoIP.dat /usr/share/metaclash/GeoSite.dat; do
      printf '%s\n' "$_package_files" | grep -Fxq "$_owned" && [ -f "$_owned" ] && [ -r "$_owned" ] \
        || die "Incomplete beta.63 package inventory; refusing purge"
    done
  else
    die "Package file list lacks preflight helper; reset cancelled"
  fi

  # During upgrade let the running daemon release only its owned resources.
  if [ "$SUBCOMMAND" = upgrade ]; then stop_for_upgrade; else restore_system_state; fi

  # 2. Clear runtime and user files, not package-owned helpers/templates/geodata.
  # Walk depth-first without following symlinks; package directories may contain
  # user data, so preserving an entire directory would not be a reset.
  rm -rf /var/run/metaclash || die "Cannot clear runtime state"
  for _dir in /etc/metaclash /usr/share/metaclash; do
    [ -d "$_dir" ] || continue
    _reset_entries=$(find "$_dir" -depth -mindepth 1) || die "Cannot inspect user data in $_dir"
    printf '%s\n' "$_reset_entries" | while IFS= read -r _file; do
      [ -n "$_file" ] || continue
      case "$_file" in
        "$_dir"/*) ;;
        *) exit 1 ;; # reject malformed/newline-split entries, never leave scope
      esac
      if [ -d "$_file" ] && [ ! -L "$_file" ]; then
        continue
      fi
      case "$_file" in
        /etc/metaclash/config.toml|/etc/metaclash/overrides.yaml) ;;
        *) printf '%s\n' "$_package_files" | grep -Fxq "$_file" && continue ;;
      esac
      rm -f "$_file" || exit 1
    done || die "Cannot clear user data in $_dir"
  done

  # Old prerm snapshots must not resurrect subscriptions/secrets on upgrade.
  rm -f /tmp/clashforge-config.bak /tmp/clashforge-ed25519.bak \
    /tmp/clashforge-nodes.bak /tmp/clashforge-nodes-key.bak \
    /tmp/clashforge-cf-config.bak || die "Cannot clear upgrade backups"
  rm -f /var/log/clashforge.log /var/log/metaclash.log \
    /tmp/clashforge.log /tmp/metaclash.log || die "Cannot clear logs"
  mkdir -p /etc/metaclash /var/run/metaclash /usr/share/metaclash \
    || die "Cannot recreate required directories"

  # Installed IPKs need not ship config.toml.example or the CONTROL postinst as
  # a data file. Generate a safe first-install UI config without invoking an
  # installer (which could restore old backups and start the service itself).
  cat > /etc/metaclash/config.toml <<'TOML'
[core]
binary = "/usr/bin/mihomo-clashforge"
runtime_dir = "/var/run/metaclash"
data_dir = "/etc/metaclash"
max_restarts = 3
auto_start_core = false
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
apply_on_start = false
bypass_lan = true
[dns]
enable = false
dnsmasq_mode = "none"
apply_on_start = false
[security]
api_secret = ""
allow_lan = true
[log]
level = "warning"
[update]
auto_subscription = true
subscription_interval = "6h"
auto_geoip = false
auto_geosite = false
TOML
  [ "$?" -eq 0 ] || die "Cannot write first-install configuration"

  if [ "$AUTO_START" = "1" ]; then
    step "Starting ClashForge..."
    /etc/init.d/clashforge start \
      || die "Start failed — check /etc/init.d/clashforge status"
    ok "ClashForge service start requested (runtime takeover not verified)."
  else
    echo "" >&2
    ok "Reset complete. Run '/etc/init.d/clashforge start' to start, or use --start flag."
  fi
}

# ══════════════════════════════════════════════════════════════════════════════
# SUBCOMMAND: upgrade
# ══════════════════════════════════════════════════════════════════════════════
package_installed() {
  _status=$(opkg status "$1") || return 1
  printf '%s\n' "$_status" | grep -qE '^Status: [^ ]+ [^ ]+ installed$'
}

ensure_upgrade_dependencies() {
  # Release IPKs require both packages, even if the old config uses mode none.
  # Avoid a feed dependency on fully provisioned/offline routers.
  set --
  package_installed ca-bundle || set -- "$@" ca-bundle
  if ! package_installed ip-full || ! ip -N -d -o rule show >/dev/null 2>&1; then
    set -- "$@" ip-full
  fi
  if [ "$#" -gt 0 ]; then
    log "Installing required packages before upgrade: $*"
    opkg update && opkg install "$@" || die "Cannot acquire $* from the router's configured feeds; upgrade cancelled before stopping ClashForge"
  fi
  package_installed ca-bundle && package_installed ip-full || die "Required ca-bundle/ip-full not installed; upgrade cancelled"
  # Verify the active PATH/alternatives, not just opkg's package database.
  hash -r
  ip -N -d -o rule show >/dev/null || die "ip-full must provide working ip -N -d -o rule show; check PATH/alternatives and policy routing permissions. Upgrade cancelled"
}

stop_for_upgrade() {
  if [ -x /etc/init.d/clashforge ]; then
    /etc/init.d/clashforge stop || die "Could not stop ClashForge; package not replaced"
  elif [ "$_was_running" = 1 ]; then
    die "Active ClashForge has no service stop hook; refusing unowned network cleanup"
  fi
}

cmd_upgrade() {
  log "Upgrading ClashForge..."

  if [ "$DRY_RUN" = 1 ]; then
    log "[dry-run] Stage IPK, verify ca-bundle/ip-full and package dependencies, then stop and install (purge=$PURGE)"
    return 0
  fi
  command -v opkg >/dev/null || die "IPK upgrades require opkg"
  if [ -n "$LOCAL_IPK" ]; then
    log "Using pre-staged local IPK: $LOCAL_IPK"
    [ -f "$LOCAL_IPK" ] && [ -s "$LOCAL_IPK" ] || die "Missing or empty --local-ipk: $LOCAL_IPK"
    case "$LOCAL_IPK" in /*) TMP_IPK="$LOCAL_IPK" ;; *) TMP_IPK="$PWD/$LOCAL_IPK" ;; esac
    if [ "$PURGE" = 1 ]; then
      _src=$(readlink -f "$TMP_IPK") && _parent=$(readlink -f "${TMP_IPK%/*}") || die "Cannot resolve --local-ipk"
      for _dir in /etc/metaclash /usr/share/metaclash /var/run/metaclash; do
        [ -d "$_dir" ] || continue
        _root=$(readlink -f "$_dir") || die "Cannot verify purge root: $_dir"
        case "$_src" in "$_root"/*) die "Move --local-ipk outside the purge directories first" ;; esac
        case "$_parent/" in "$_root"/*) die "Move --local-ipk outside the purge directories first" ;; esac
      done
    fi
    TAG="(local IPK)"
  fi
  ensure_upgrade_dependencies
  if [ -z "$LOCAL_IPK" ]; then
    _upgrade_dir=$(mktemp -d /tmp/cf-upgrade.XXXXXX) || die "Cannot stage upgrade"
    trap 'rm -rf "$_upgrade_dir"' EXIT
    download_ipk
  fi
  opkg --noaction install --force-downgrade "$TMP_IPK" || die "Candidate IPK/dependency check failed; old service not stopped"

  # ── Snapshot running state BEFORE we stop anything ─────────────────────────
  # If clashforge was running (processes alive or takeover tables present or
  # init.d service is enabled), we must restart it after the new IPK is installed
  # so the user does not lose network connectivity.
  _was_running=0
  pgrep -f "/usr/bin/clashforge"        >/dev/null 2>&1 && _was_running=1
  pgrep -f "/usr/bin/mihomo-clashforge"  >/dev/null 2>&1 && _was_running=1
  nft list table inet metaclash          >/dev/null 2>&1 && _was_running=1
  # Also treat init.d-enabled-but-not-yet-started as "should start after upgrade"
  if [ "$_was_running" = "0" ] && [ -f /etc/init.d/clashforge ]; then
    /etc/init.d/clashforge enabled 2>/dev/null && _was_running=1 || true
  fi

  if [ "$PURGE" = "1" ]; then
    # Do not run the old package's postrm: it flushes whole routing tables
    # and deletes /tmp/clashforge*, including caller-supplied local IPKs.
    if package_installed clashforge; then
      YES=1; AUTO_START=0; cmd_reset
    else
      # No verified package inventory: never infer that existing files are ours.
      for _dir in /etc/metaclash /usr/share/metaclash /var/run/metaclash; do
        [ ! -e "$_dir" ] && [ ! -L "$_dir" ] || die "No installed package inventory for $_dir; refusing purge"
      done
      [ "$_was_running" = 0 ] || die "No package inventory for running ClashForge; refusing purge"
      rm -f /tmp/clashforge-config.bak /tmp/clashforge-ed25519.bak \
        /tmp/clashforge-nodes.bak /tmp/clashforge-nodes-key.bak /tmp/clashforge-cf-config.bak
    fi
    ok "Purge complete"
    # After a full purge there is no configuration to start from; skip auto-restart.
    _was_running=0
  else
    # Normal upgrade: stop takeover, preserve /etc/metaclash config
    stop_for_upgrade
  fi

  log "Installing via opkg with dependency checks enabled..."
  opkg install --force-downgrade "$TMP_IPK" \
    || die "opkg install failed"
  ok "opkg install complete"

  # ── Re-enable and start the service if it was running before upgrade ────────
  if [ "$_was_running" = "1" ]; then
    log "Service was running before upgrade — restarting with new version..."
    /etc/init.d/clashforge enable 2>/dev/null || true
    if /etc/init.d/clashforge start; then
      ok "clashforge service start requested (runtime takeover not verified)"
    else
      die "Package installed, but service start failed — check: /etc/init.d/clashforge status"
    fi
  else
    log "Service was not running before upgrade — skipping auto-start"
    log "To start: /etc/init.d/clashforge enable && /etc/init.d/clashforge start"
  fi

  _router_ip=$(ip -4 addr show br-lan 2>/dev/null | awk '/inet /{split($2,a,"/"); print a[1]; exit}')
  [ -z "$_router_ip" ] && _router_ip=$(ip -4 addr show 2>/dev/null \
    | awk '/inet /{split($2,a,"/"); if(a[1]!="127.0.0.1"){print a[1];exit}}')
  [ -z "$_router_ip" ] && _router_ip="<router-ip>"

  echo "" >&2
  ok "ClashForge $TAG installed!"
  ok "Web UI → http://${_router_ip}:7777"
  echo "" >&2
}

# ══════════════════════════════════════════════════════════════════════════════
# SUBCOMMAND: uninstall
# ══════════════════════════════════════════════════════════════════════════════
cmd_uninstall() {
  if [ "$PURGE_ALL" = "1" ]; then
    log "Uninstalling ClashForge (--purge-all: ALL data, keys, and secrets will be permanently deleted)..."
  elif [ "$KEEP_CONFIG" = "1" ]; then
    log "Uninstalling ClashForge (--keep-config: /etc/metaclash will be preserved)..."
  else
    log "Uninstalling ClashForge..."
  fi

  if [ "$YES" != "1" ]; then
    if [ "$PURGE_ALL" = "1" ]; then
      printf "[clashforge] ⚠️  --purge-all will permanently delete ALL ClashForge data including\n" >&2
      printf "             Cloudflare API tokens, encryption keys, subscriptions, and node configs.\n" >&2
      printf "             This CANNOT be undone. Continue? [y/N] "
    else
      printf "[clashforge] This will completely remove ClashForge and all its data. Continue? [y/N] "
    fi
    read -r _reply
    case "$_reply" in
      y|Y|yes|YES) ;;
      *) log "Aborted."; exit 0 ;;
    esac
  fi

  # 1. Stop all services and restore network state
  restore_system_state

  # 2. Disable init script to prevent auto-start on reboot
  /etc/init.d/clashforge disable 2>/dev/null || true

  # 3. Wipe config/data BEFORE opkg remove, so opkg conffiles mechanism
  #    cannot resurrect any files after the rm.
  #    ALSO delete the /tmp/clashforge-*.bak files that prerm creates during
  #    upgrades.  These persist across reboots on tmpfs and postinst will
  #    restore them on the next install, silently un-doing our wipe.
  if [ "$PURGE_ALL" = "1" ]; then
    step "Purging ALL ClashForge data (--purge-all)..."
    rm -rf /etc/metaclash        && ok "Removed /etc/metaclash (config + keys + secrets)" || true
    rm -rf /usr/share/metaclash  && ok "Removed /usr/share/metaclash (GeoData)"           || true
    rm -rf /var/run/metaclash    && ok "Removed /var/run/metaclash (runtime)"              || true
    rm -f  /var/log/clashforge.log && ok "Removed /var/log/clashforge.log"                 || true
    # Remove legacy SSH key location (older versions stored it in /root/.ssh/)
    rm -f  /root/.ssh/clashforge_ed25519 2>/dev/null && ok "Removed legacy /root/.ssh/clashforge_ed25519" || true
    # Wipe prerm upgrade-backup files so postinst cannot resurrect data on re-install
    rm -f /tmp/clashforge-config.bak \
          /tmp/clashforge-ed25519.bak \
          /tmp/clashforge-nodes.bak \
          /tmp/clashforge-nodes-key.bak \
          /tmp/clashforge-cf-config.bak \
          2>/dev/null && ok "Cleared /tmp prerm upgrade backups" || true
    # Belt-and-suspenders: also wipe any other tmpfs caches
    rm -rf /tmp/metaclash 2>/dev/null && ok "Removed /tmp/metaclash" || true
    rm -f  /tmp/clashforge*.log /tmp/clashforge*.tmp 2>/dev/null || true
  elif [ "$KEEP_CONFIG" = "1" ]; then
    step "Removing runtime and geodata (preserving /etc/metaclash)..."
    rm -rf /usr/share/metaclash  && ok "Removed /usr/share/metaclash" || true
    rm -rf /var/run/metaclash    && ok "Removed /var/run/metaclash"   || true
    rm -f  /var/log/clashforge.log && ok "Removed clashforge.log"     || true
    ok "/etc/metaclash preserved (--keep-config)"
  else
    step "Removing runtime, geodata and config..."
    rm -rf /etc/metaclash        && ok "Removed /etc/metaclash"       || true
    rm -rf /usr/share/metaclash  && ok "Removed /usr/share/metaclash" || true
    rm -rf /var/run/metaclash    && ok "Removed /var/run/metaclash"   || true
    rm -f  /var/log/clashforge.log && ok "Removed clashforge.log"     || true
    # Also clear prerm upgrade backups so a subsequent fresh install won't
    # silently restore the old config/nodes/keys
    rm -f /tmp/clashforge-config.bak \
          /tmp/clashforge-ed25519.bak \
          /tmp/clashforge-nodes.bak \
          /tmp/clashforge-nodes-key.bak \
          /tmp/clashforge-cf-config.bak \
          2>/dev/null || true
  fi

  # 4. Remove opkg package (runs prerm/postrm scripts)
  #    Done AFTER data removal so opkg's conffiles mechanism cannot restore files.
  step "Removing opkg package..."
  if command -v opkg >/dev/null 2>&1 && opkg status clashforge 2>/dev/null | grep -q "^Package:"; then
    opkg remove clashforge 2>/dev/null \
      && ok "opkg package removed" \
      || warn "opkg remove returned non-zero — check: opkg status clashforge"
  else
    ok "opkg package not installed, skipping"
  fi

  # 5. Final belt-and-suspenders: remove binaries that opkg may have left behind
  if [ "$PURGE_ALL" = "1" ]; then
    rm -f /usr/bin/clashforge /usr/bin/mihomo-clashforge 2>/dev/null || true
    ok "Removed binaries (/usr/bin/clashforge, /usr/bin/mihomo-clashforge)"
  fi

  # 6. Final verification
  print_state_summary
  echo "" >&2
  if [ "$PURGE_ALL" = "1" ]; then
    ok "ClashForge fully purged. All data, keys and secrets have been deleted."
  else
    ok "ClashForge uninstalled. Router restored to pre-install state."
  fi
}

# ══════════════════════════════════════════════════════════════════════════════
# SUBCOMMAND: check
#
# Lightweight connectivity & IP probe — prints results directly to stdout.
# Mirrors the "IP检查 + 连通性检测" panels shown in the ClashForge web UI.
# ══════════════════════════════════════════════════════════════════════════════
cmd_check() {
  _MIXED_PORT="7893"
  _API_BASE="http://127.0.0.1:7777/api/v1"

  # ── tiny HTTP helper (wget or curl) ────────────────────────────────────────
  _get() {
    url="$1"; proxy="$2"; timeout="${3:-8}"
    if [ -n "$proxy" ]; then
      if command -v curl >/dev/null 2>&1; then
        curl -fsSL --max-time "$timeout" --proxy "$proxy" \
             -A "clashforgectl-check/1.0" "$url" 2>/dev/null
      else
        http_proxy="$proxy" wget -qO- --timeout="$timeout" \
             --user-agent="clashforgectl-check/1.0" "$url" 2>/dev/null
      fi
    else
      if command -v curl >/dev/null 2>&1; then
        curl -fsSL --max-time "$timeout" \
             -A "clashforgectl-check/1.0" "$url" 2>/dev/null
      else
        wget -qO- --timeout="$timeout" \
             --user-agent="clashforgectl-check/1.0" "$url" 2>/dev/null
      fi
    fi
  }

  # ── check if ClashForge API + mixed proxy are up ───────────────────────────
  _cf_api_ok=0
  _cf_proxy_ok=0
  # Use -sSL (no -f) so 401/403 from auth middleware still counts as "reachable"
  if command -v curl >/dev/null 2>&1; then
    _api_resp="$(curl -sSL --max-time 4 -A "clashforgectl-check/1.0" \
                      "$_API_BASE/health/check" 2>/dev/null || true)"
  else
    _api_resp="$(wget -qO- --timeout=4 --user-agent="clashforgectl-check/1.0" \
                      "$_API_BASE/health/check" 2>/dev/null || true)"
  fi
  [ -n "$_api_resp" ] && _cf_api_ok=1
  # Test mixed proxy: netstat is always present on OpenWrt/BusyBox and shows all
  # interfaces. BusyBox nc has no -z flag, and mihomo binds :::PORT (IPv6 dual-stack)
  # so connecting to 127.0.0.1 fails even when the port is open.
  netstat -tlnp 2>/dev/null | grep -q ":${_MIXED_PORT} " && _cf_proxy_ok=1 || true

  _PROXY=""
  [ "$_cf_proxy_ok" = "1" ] && _PROXY="http://127.0.0.1:$_MIXED_PORT"

  printf "\n"
  printf "═══════════════════════════════════════════════════════\n"
  printf "  ClashForge Connectivity Check\n"
  printf "═══════════════════════════════════════════════════════\n"

  # ── Service status ─────────────────────────────────────────────────────────
  printf "\n[Service]\n"
  if [ "$_cf_api_ok" = "1" ]; then
    printf "  ClashForge API  : ✓ running (http://127.0.0.1:7777)\n"
  else
    printf "  ClashForge API  : ✗ not reachable\n"
  fi
  if [ "$_cf_proxy_ok" = "1" ]; then
    printf "  Mixed proxy     : ✓ port %s active\n" "$_MIXED_PORT"
  else
    printf "  Mixed proxy     : ✗ port %s not active\n" "$_MIXED_PORT"
  fi

  # ── IP check providers ─────────────────────────────────────────────────────
  # Note: use direct connections (no explicit proxy). The router's own traffic
  # is routed through the transparent proxy (policy routing fwmark 0x1a3).
  # Port 7893 mixed proxy requires credentials (407) for explicit proxy usage.
  printf "\n[Egress IP]\n"

  _check_ip() {
    label="$1"; url="$2"; jq_ip="$3"; jq_loc="$4"
    _body="$(_get "$url" "" 8)" || true
    if [ -z "$_body" ]; then
      printf "  %-10s : ✗ (request failed)\n" "$label"
      return
    fi
    # Poor-man's JSON field extraction (no jq required on router)
    _ip="$(printf '%s' "$_body" | grep -o "\"${jq_ip}\":\"[^\"]*\"" | head -1 | cut -d'"' -f4)"
    if [ -n "$jq_loc" ]; then
      _loc="$(printf '%s' "$_body" | grep -o "\"${jq_loc}\":\"[^\"]*\"" | head -1 | cut -d'"' -f4)"
    else
      _loc=""
    fi
    if [ -n "$_ip" ]; then
      if [ -n "$_loc" ]; then
        printf "  %-10s : ✓ %-42s  %s\n" "$label" "$_ip" "$_loc"
      else
        printf "  %-10s : ✓ %s\n" "$label" "$_ip"
      fi
    else
      printf "  %-10s : ✗ (unexpected response)\n" "$label"
    fi
  }

  _check_ip "IP.SB"  "https://api.ip.sb/geoip"               "ip"      "country"
  _check_ip "ipify"  "https://api.ipify.org?format=json"      "ip"      ""
  _check_ip "ip-api" "http://ip-api.com/json?fields=query,isp,country" "query" "country"

  # ── Access checks ──────────────────────────────────────────────────────────
  # Direct connections — transparent proxy handles routing, no explicit proxy needed.
  printf "\n[Access Check]  (via transparent proxy / policy routing)\n"

  _check_url() {
    label="$1"; url="$2"
    _ts_start="$(date +%s)"
    if command -v curl >/dev/null 2>&1; then
      # curl already outputs "000" for %{http_code} on connection failure —
      # do NOT add || echo "000" or the code becomes "000000".
      _code="$(curl -sSL --max-time 12 \
                    -A "clashforgectl-check/1.0" \
                    -o /dev/null -w "%{http_code}" "$url" 2>/dev/null)" || true
      [ -z "$_code" ] && _code="000"
    else
      _code="$(wget -qO/dev/null --timeout=12 \
                    --server-response "$url" 2>&1 | awk '/HTTP\//{code=$2} END{print code}')" || true
      [ -z "$_code" ] && _code="000"
    fi
    _ts_end="$(date +%s)"
    _ms=$(( (_ts_end - _ts_start) * 1000 ))
    if printf '%s' "$_code" | grep -qE '^[23][0-9][0-9]$'; then
      printf "  %-20s : ✓ HTTP %s  (%s ms)\n" "$label" "$_code" "$_ms"
    elif [ "$_code" = "000" ]; then
      printf "  %-20s : ✗ (timeout or no route)\n" "$label"
    else
      printf "  %-20s : ✗ HTTP %s\n" "$label" "$_code"
    fi
  }

  _check_url "taobao.com"        "https://www.taobao.com"
  _check_url "music.163.com"     "https://music.163.com"
  _check_url "github.com"        "https://github.com"
  _check_url "google.com"        "https://www.google.com"
  _check_url "chat.openai.com"   "https://chat.openai.com"
  _check_url "gemini.google.com" "https://gemini.google.com"

  # ── nftables takeover ──────────────────────────────────────────────────────
  printf "\n[Takeover]\n"
  if nft list table inet metaclash >/dev/null 2>&1; then
    printf "  nft metaclash   : ✓ active\n"
  else
    printf "  nft metaclash   : ✗ not loaded\n"
  fi
  if ip rule list 2>/dev/null | grep -q "0x1a3"; then
    printf "  policy routing  : ✓ rule 0x1a3 present\n"
  else
    printf "  policy routing  : ✗ rule 0x1a3 absent\n"
  fi

  printf "\n"
}

# ══════════════════════════════════════════════════════════════════════════════
# SUBCOMMAND: diag
#
# Full diagnostic report covering all 23 sections.
# Originally standalone as openwrt/files/usr/bin/clashforge-diag — now
# integrated here as the single canonical diagnostic entry point.
# ══════════════════════════════════════════════════════════════════════════════
cmd_diag() {
  _API="http://127.0.0.1:7777/api/v1"
  _SEP="════════════════════════════════════════"

  _diag_section() { printf "\n%s\n%s\n" "$_SEP" "$*"; }
  _diag_run()     { printf "\n▶ %s\n" "$*"; eval "$*" 2>&1 || true; }

  # _do_diag writes everything to stdout; the caller decides where to route it.
  _do_diag() {
    set +e   # Individual probe failures must not abort the report

    _diag_section "【0】Collection time / System info"
    date
    uname -a
    cat /etc/openwrt_release 2>/dev/null || true

    _diag_section "【1】Process state"
    _diag_run "ps w 2>/dev/null | grep -E 'mihomo|clashforge|dnsmasq|PID' | grep -v grep"

    _mihomo_pid=$(ps 2>/dev/null | grep mihomo | grep -v grep | awk '{print $1}' | head -1)
    if [ -n "$_mihomo_pid" ]; then
      echo "mihomo PID: $_mihomo_pid"
      cat /proc/"$_mihomo_pid"/status 2>/dev/null || true
      printf "cmdline: "
      cat /proc/"$_mihomo_pid"/cmdline 2>/dev/null | tr '\0' ' '
      echo ""
      cat /proc/"$_mihomo_pid"/stat 2>/dev/null | awk '{print "starttime(ticks):", $22}'
    else
      echo "⚠ mihomo process not found"
    fi

    _diag_section "【2】Port bindings — /proc/net/tcp (LISTEN state=0A)"
    echo "Common ports hex: 7777=1E61  7874=1EC2  7893=1EE5  53=0035"
    awk 'NR>1 && $4=="0A" {print}' /proc/net/tcp  2>/dev/null | head -40
    awk 'NR>1 && $4=="0A" {print}' /proc/net/tcp6 2>/dev/null | head -40

    _diag_section "【2b】Port bindings — /proc/net/udp (all bound)"
    awk 'NR>1 {print}' /proc/net/udp  2>/dev/null | head -40
    awk 'NR>1 {print}' /proc/net/udp6 2>/dev/null | head -40

    _diag_section "【2c】ss / netstat snapshot"
    ss -tlnpu 2>/dev/null || netstat -tlnpu 2>/dev/null || echo "ss/netstat not available"

    _diag_section "【3】ClashForge API — status (127.0.0.1:7777)"
    _diag_run "curl -sf --max-time 5 '${_API}/status'"
    echo ""

    _diag_section "【3b】ClashForge API — running config ports"
    _diag_run "curl -sf --max-time 5 '${_API}/config'"
    echo ""

    _diag_section "【3c】ClashForge API — port check (/setup/port-check)"
    _diag_run "curl -sf --max-time 10 '${_API}/setup/port-check'"
    echo ""

    _diag_section "【3d】ClashForge API — core version"
    _diag_run "curl -sf --max-time 5 '${_API}/core/version'"
    echo ""

    _diag_section "【4】ClashForge config files (config.toml)"
    for _p in /etc/metaclash/config.toml /etc/clashforge/config.toml; do
      if [ -f "$_p" ]; then
        echo "=== $_p ==="
        cat "$_p"
        echo ""
      fi
    done

    _diag_section "【5】Mihomo generated config (config.yaml)"
    for _p in /etc/metaclash/config.yaml \
               /etc/clashforge/config.yaml \
               /tmp/metaclash/config.yaml \
               /var/run/metaclash/config.yaml; do
      if [ -f "$_p" ]; then
        echo "=== $_p ==="
        cat "$_p"
        echo ""
      fi
    done
    echo "--- via API ---"
    _diag_run "curl -sf --max-time 5 '${_API}/config/mihomo'"
    echo ""

    _diag_section "【6】DNS state"
    _diag_run "cat /etc/resolv.conf"

    echo "--- dnsmasq main config (non-comment lines) ---"
    grep -vE "^#|^$" /etc/dnsmasq.conf 2>/dev/null || true

    echo "--- dnsmasq.d/ ---"
    ls -la /etc/dnsmasq.d/ 2>/dev/null || echo "directory does not exist"
    for _f in /etc/dnsmasq.d/*; do
      [ -f "$_f" ] && echo "=== $_f ===" && cat "$_f" && echo "" || true
    done

    echo "--- nslookup google.com (system DNS chain) ---"
    nslookup google.com 2>&1 || true

    echo "--- nslookup google.com via 127.0.0.1 (mihomo DNS) ---"
    nslookup google.com 127.0.0.1 2>&1 || true

    _diag_section "【7】nftables rules"
    _diag_run "nft list ruleset"
    _diag_run "nft list table inet metaclash 2>&1"

    _diag_section "【8】IP policy routing"
    _diag_run "ip rule list"
    _diag_run "ip route show table 100 2>/dev/null || ip route show table all | grep 'table 100'"
    _diag_run "ip route show"

    _diag_section "【9】Network interfaces"
    _diag_run "ip addr show"
    _diag_run "ip link show"

    _diag_section "【10】System resources"
    _diag_run "free"
    _diag_run "df -h"
    _diag_run "uptime"

    _diag_section "【11】OpenWrt service registration"
    ls -la /etc/init.d/ 2>/dev/null | grep -iE "clash|mihomo|metaclash" || echo "no related init.d entries"
    for _svc in clashforge metaclash mihomo; do
      if [ -f "/etc/init.d/$_svc" ]; then
        echo "=== /etc/init.d/$_svc ==="
        /etc/init.d/"$_svc" enabled 2>/dev/null && echo "enabled" || echo "disabled/unknown"
      fi
    done

    _diag_section "【12】System logs (last 150 lines)"
    logread 2>/dev/null | tail -150 || \
      cat /var/log/messages 2>/dev/null | tail -150 || \
      dmesg | tail -50 || \
      echo "Cannot retrieve system logs"

    _diag_section "【13】ClashForge log files"
    for _p in /var/log/clashforge.log /var/log/metaclash.log \
               /tmp/clashforge.log    /tmp/metaclash.log; do
      if [ -f "$_p" ]; then
        echo "=== $_p (last 100 lines) ==="
        tail -100 "$_p"
        echo ""
      fi
    done

    _diag_section "【14】Mihomo binary and version"
    for _p in /usr/bin/mihomo /usr/bin/mihomo-clashforge \
               /usr/local/bin/mihomo /opt/mihomo/mihomo; do
      if [ -f "$_p" ]; then
        echo "=== $_p ==="
        ls -lh "$_p"
        "$_p" -v 2>&1 | head -3 || true
      fi
    done

    _diag_section "【15】ClashForge binary and version"
    for _p in /usr/bin/clashforge /usr/local/bin/clashforge; do
      if [ -f "$_p" ]; then
        echo "=== $_p ==="
        ls -lh "$_p"
        "$_p" version 2>&1 | head -3 || true
      fi
    done

    _diag_section "【16】/etc/metaclash and /usr/share/metaclash directory structure"
    find /etc/metaclash /etc/clashforge /usr/share/metaclash 2>/dev/null -maxdepth 4 | head -80 || true
    ls -laR /etc/metaclash 2>/dev/null | head -80 || true
    ls -laR /usr/share/metaclash 2>/dev/null | head -20 || true

    _diag_section "【17】Connectivity probes"
    echo "--- Direct ipify (no proxy) ---"
    curl -sf --max-time 8 https://api.ipify.org 2>&1 || echo "failed"
    echo ""

    echo "--- Via mixed port proxy (127.0.0.1:7893) ---"
    curl -sf --max-time 8 --proxy http://127.0.0.1:7893 https://api.ipify.org 2>&1 || echo "failed"
    echo ""

    echo "--- TCP port checks ---"
    for _port in 7777 7874 7893 53; do
      _r=$(curl --connect-timeout 1 --max-time 2 -o /dev/null \
            -w "HTTP %{http_code}" "http://127.0.0.1:$_port" 2>&1 || echo "refused/timeout")
      echo "  :$_port → $_r"
    done

    _diag_section "【18】OOM / Crash records"
    dmesg 2>/dev/null | grep -iE "kill|oom|segfault|mihomo|clashforge" | tail -20 || true
    cat /proc/last_kmsg 2>/dev/null | grep -iE "kill|oom|segfault" | tail -10 || true

    _diag_section "【19】ESTABLISHED TCP connections (Mihomo active connections)"
    awk 'NR>1 && $4=="01" {count++} END {print "ESTABLISHED:", count+0}' \
      /proc/net/tcp 2>/dev/null || true

    _diag_section "【20】Collection complete"
    date
    echo "Report: $DIAG_OUTPUT"
  }

  # Apply optional redaction filter (best-effort, not a security guarantee)
  _apply_redact() {
    sed \
      -e 's|https\?://[^ ]*@[^ "]*|<REDACTED_URL>|g' \
      -e 's|[Aa]uthorization:[[:space:]]*[^ ]*|Authorization: <REDACTED>|g' \
      -e 's|[Tt]oken=[^&" ]*|token=<REDACTED>|g' \
      -e 's|[Pp]assword=[^&" ]*|password=<REDACTED>|g' \
      -e 's|[Ss]ecret=[^&" ]*|secret=<REDACTED>|g' \
      -e 's|"Authorization":"[^"]*"|"Authorization":"<REDACTED>"|g'
  }

  log "Collecting diagnostic report..."
  log "Output: $DIAG_OUTPUT"

  if [ "$DIAG_REDACT" = "1" ]; then
    warn "Redaction enabled (best-effort — treat report as sensitive data)"
    if [ "$DIAG_STDOUT" = "1" ]; then
      _do_diag 2>&1 | _apply_redact | tee "$DIAG_OUTPUT"
    else
      _do_diag 2>&1 | _apply_redact > "$DIAG_OUTPUT"
    fi
  else
    if [ "$DIAG_STDOUT" = "1" ]; then
      _do_diag 2>&1 | tee "$DIAG_OUTPUT"
    else
      _do_diag > "$DIAG_OUTPUT" 2>&1
    fi
  fi

  echo "" >&2
  ok "Diagnostic report saved to: $DIAG_OUTPUT"
  printf "[clashforge]    scp root@<router-ip>:%s ./\n" "$DIAG_OUTPUT" >&2
}

# ══════════════════════════════════════════════════════════════════════════════
# SUBCOMMAND: openclash
#
# Scan for running OpenClash processes, installed package, and init.d service.
# Use --kill to stop the service and kill all detected processes.
# ══════════════════════════════════════════════════════════════════════════════
cmd_openclash() {
  printf "\n"
  printf "═══════════════════════════════════════════════════════\n"
  printf "  OpenClash Scanner\n"
  printf "═══════════════════════════════════════════════════════\n"

  _found_pids=""
  _found_count=0

  # ── Process scan via /proc ─────────────────────────────────────────────────
  printf "\n[Processes]\n"
  for _pid in $(ls /proc 2>/dev/null | grep '^[0-9]'); do
    _cmdline=$(cat /proc/"$_pid"/cmdline 2>/dev/null | tr '\0' ' ' || true)
    _match=0
    case "$_cmdline" in
      *openclash*)            _match=1 ;;
      */tmp/openclash_core/*) _match=1 ;;
      */tmp/clash*)           _match=1 ;;
      */usr/lib/openclash/*)  _match=1 ;;
    esac
    # Exclude clashforge itself to avoid false positives
    case "$_cmdline" in
      *clashforge*|*mihomo-clashforge*) _match=0 ;;
    esac
    if [ "$_match" = "1" ]; then
      printf "  PID %-6s : %s\n" "$_pid" "$_cmdline"
      _found_pids="$_found_pids $_pid"
      _found_count=$((_found_count + 1))
    fi
  done
  [ "$_found_count" = "0" ] && printf "  (none found)\n"

  # ── init.d service ─────────────────────────────────────────────────────────
  printf "\n[Service]\n"
  _svc_present=0
  if [ -f /etc/init.d/openclash ]; then
    _oc_enabled=$(/etc/init.d/openclash enabled 2>/dev/null && echo "enabled" || echo "disabled")
    printf "  /etc/init.d/openclash : present (%s)\n" "$_oc_enabled"
    _svc_present=1
  else
    printf "  /etc/init.d/openclash : not found\n"
  fi

  # ── opkg package ───────────────────────────────────────────────────────────
  printf "\n[Package]\n"
  _pkg_present=0
  if command -v opkg >/dev/null 2>&1; then
    if opkg status luci-app-openclash 2>/dev/null | grep -q "^Package:"; then
      _oc_ver=$(opkg status luci-app-openclash 2>/dev/null | awk '/^Version:/{print $2}')
      printf "  luci-app-openclash : installed (%s)\n" "$_oc_ver"
      _pkg_present=1
    else
      printf "  luci-app-openclash : not installed\n"
    fi
  else
    printf "  opkg : not available\n"
  fi

  # ── data directories ───────────────────────────────────────────────────────
  printf "\n[Directories]\n"
  _dir_found=0
  for _dir in /etc/openclash /tmp/openclash_core /tmp/openclash /usr/lib/openclash; do
    if [ -d "$_dir" ]; then
      printf "  %s : exists\n" "$_dir"
      _dir_found=$((_dir_found + 1))
    fi
  done
  [ "$_dir_found" = "0" ] && printf "  (none found)\n"

  # ── kill ───────────────────────────────────────────────────────────────────
  if [ "$KILL_OPENCLASH" = "1" ]; then
    printf "\n[Killing OpenClash]\n"
    if [ "$_found_count" = "0" ] && [ "$_svc_present" = "0" ]; then
      printf "  Nothing to kill.\n"
    else
      # Stop service first
      if [ "$_svc_present" = "1" ]; then
        /etc/init.d/openclash stop    2>/dev/null && printf "  Service stopped\n"    || printf "  Service stop returned non-zero\n"
        /etc/init.d/openclash disable 2>/dev/null && printf "  Service disabled\n"   || true
      fi
      # SIGTERM, wait, then SIGKILL
      if [ -n "$_found_pids" ]; then
        # shellcheck disable=SC2086
        kill $_found_pids 2>/dev/null || true
        sleep 1
        for _pid in $_found_pids; do
          [ -d "/proc/$_pid" ] && kill -9 "$_pid" 2>/dev/null && printf "  Force-killed PID %s\n" "$_pid" || true
        done
      fi
      printf "  Done.\n"
    fi
  else
    if [ "$_found_count" -gt 0 ] || [ "$_svc_present" = "1" ]; then
      printf "\n  To kill all OpenClash processes: clashforgectl openclash --kill\n"
    fi
  fi

  printf "\n"
}

# ══════════════════════════════════════════════════════════════════════════════
# SUBCOMMAND: compat
#
# Pre-install compatibility check. Verifies architecture, memory, storage,
# firewall backend, port availability, and existing conflicting packages.
# ══════════════════════════════════════════════════════════════════════════════
cmd_compat() {
  printf "\n"
  printf "═══════════════════════════════════════════════════════\n"
  printf "  ClashForge Pre-Install Compatibility Check\n"
  printf "═══════════════════════════════════════════════════════\n"

  _pass=0; _warn=0; _fail=0

  _compat_ok()   { printf "  [✓] %s\n" "$*"; _pass=$((_pass + 1)); }
  _compat_warn() { printf "  [!] %s\n" "$*"; _warn=$((_warn + 1)); }
  _compat_fail() { printf "  [✗] %s\n" "$*"; _fail=$((_fail + 1)); }

  # ── CPU architecture ───────────────────────────────────────────────────────
  printf "\n[CPU Architecture]\n"
  _arch=$(uname -m 2>/dev/null || echo "unknown")
  case "$_arch" in
    x86_64|amd64)   _compat_ok "x86_64 — supported" ;;
    aarch64|arm64)  _compat_ok "aarch64 — supported" ;;
    armv7*|armhf)   _compat_fail "ARMv7 — not supported by ClashForge IPKs" ;;
    mips*|mipsel*)  _compat_fail "$_arch — MIPS not supported" ;;
    *)              _compat_fail "Unknown architecture: $_arch" ;;
  esac

  # ── Package manager ────────────────────────────────────────────────────────
  printf "\n[Package Manager]\n"
  if command -v opkg >/dev/null 2>&1; then
    _compat_ok "opkg available"
  else
    _compat_fail "opkg not found — ClashForge requires OpenWrt"
  fi

  # ── OpenWrt release ────────────────────────────────────────────────────────
  printf "\n[OpenWrt Release]\n"
  if [ -f /etc/openwrt_release ]; then
    _owrt_ver=$(grep DISTRIB_RELEASE /etc/openwrt_release 2>/dev/null | cut -d= -f2 | tr -d '"')
    _compat_ok "OpenWrt ${_owrt_ver:-unknown}"
  else
    _compat_warn "/etc/openwrt_release not found — may not be genuine OpenWrt"
  fi

  # ── Kernel version (>= 5.4 for nftables tproxy) ───────────────────────────
  printf "\n[Kernel]\n"
  _kver=$(uname -r 2>/dev/null || echo "0.0")
  _kmaj=$(printf '%s' "$_kver" | cut -d. -f1)
  _kmin=$(printf '%s' "$_kver" | cut -d. -f2)
  printf "  Version: %s\n" "$_kver"
  if [ "$_kmaj" -ge 5 ] 2>/dev/null && [ "$_kmin" -ge 4 ] 2>/dev/null; then
    _compat_ok "Kernel >= 5.4 — nftables tproxy fully supported"
  elif [ "$_kmaj" -ge 5 ] 2>/dev/null; then
    _compat_warn "Kernel ${_kver} < 5.4 — nftables tproxy support may be limited"
  else
    _compat_fail "Kernel ${_kver} — too old; nftables tproxy requires >= 5.4"
  fi

  # ── Firewall backends ──────────────────────────────────────────────────────
  printf "\n[Firewall Backend]\n"
  if command -v nft >/dev/null 2>&1; then
    _compat_ok "nft (nftables) available — primary backend"
  else
    _compat_warn "nft not found — firewall_backend=nftables will not work"
  fi
  if command -v iptables >/dev/null 2>&1; then
    _compat_ok "iptables available — fallback backend"
  else
    _compat_warn "iptables not found"
  fi

  # ── TPROXY kernel support ──────────────────────────────────────────────────
  printf "\n[TProxy]\n"
  _tproxy_ok=0
  if grep -q tproxy /proc/net/ip_tables_targets 2>/dev/null; then
    _compat_ok "TPROXY iptables target present (/proc/net/ip_tables_targets)"
    _tproxy_ok=1
  fi
  if [ -f /lib/modules/"$(uname -r)"/kernel/net/netfilter/xt_TPROXY.ko ] || \
     [ -f /lib/modules/"$(uname -r)"/kernel/net/netfilter/xt_TPROXY.ko.gz ]; then
    _compat_ok "xt_TPROXY kernel module found"
    _tproxy_ok=1
  fi
  if modinfo xt_TPROXY >/dev/null 2>&1; then
    _tproxy_ok=1
  fi
  [ "$_tproxy_ok" = "0" ] && _compat_warn "TPROXY kernel module not detected — tproxy mode may not work"
  [ "$_tproxy_ok" = "1" ] && [ "$(grep -c tproxy /proc/net/ip_tables_targets 2>/dev/null || echo 0)" = "0" ] \
    && _compat_ok "TPROXY module loadable (not yet loaded)"

  # ── Memory ─────────────────────────────────────────────────────────────────
  printf "\n[Memory]\n"
  _mem_free=$(awk '/MemFree/{print $2}' /proc/meminfo 2>/dev/null || echo 0)
  _mem_total=$(awk '/MemTotal/{print $2}' /proc/meminfo 2>/dev/null || echo 0)
  _mem_available=$(awk '/MemAvailable/{print $2}' /proc/meminfo 2>/dev/null || echo "$_mem_free")
  _mem_free_mb=$((_mem_available / 1024))
  _mem_total_mb=$((_mem_total / 1024))
  printf "  Total: %s MB  Available: %s MB\n" "$_mem_total_mb" "$_mem_free_mb"
  if [ "$_mem_free_mb" -ge 64 ] 2>/dev/null; then
    _compat_ok "Available RAM >= 64 MB"
  elif [ "$_mem_free_mb" -ge 32 ] 2>/dev/null; then
    _compat_warn "Available RAM ${_mem_free_mb} MB — mihomo may be memory-constrained (recommend >= 64 MB)"
  else
    _compat_fail "Available RAM ${_mem_free_mb} MB — insufficient; minimum 32 MB required"
  fi

  # ── Disk space ─────────────────────────────────────────────────────────────
  printf "\n[Storage]\n"
  _df_etc=$(df /etc 2>/dev/null | awk 'NR==2{print $4}' || echo 0)
  _df_etc_mb=$((_df_etc / 1024))
  _df_tmp=$(df /tmp 2>/dev/null | awk 'NR==2{print $4}' || echo 0)
  _df_tmp_mb=$((_df_tmp / 1024))
  printf "  /etc free: %s MB   /tmp free: %s MB\n" "$_df_etc_mb" "$_df_tmp_mb"
  if [ "$_df_etc_mb" -ge 8 ] 2>/dev/null; then
    _compat_ok "/etc has >= 8 MB free"
  elif [ "$_df_etc_mb" -ge 4 ] 2>/dev/null; then
    _compat_warn "/etc has only ${_df_etc_mb} MB free — may be tight for ClashForge data"
  else
    _compat_fail "/etc has only ${_df_etc_mb} MB free — insufficient; need at least 8 MB"
  fi
  if [ "$_df_tmp_mb" -ge 20 ] 2>/dev/null; then
    _compat_ok "/tmp has >= 20 MB free (sufficient for IPK download)"
  else
    _compat_warn "/tmp has only ${_df_tmp_mb} MB free — may not be enough for IPK download"
  fi

  # ── Port conflicts ─────────────────────────────────────────────────────────
  printf "\n[Port Conflicts]\n"
  _CF_PORTS="7777 17890 17891 17892 17893 17895 17874 19090"
  _port_conflicts=0
  for _p in $_CF_PORTS; do
    if netstat -tlnp 2>/dev/null | grep -q ":$_p " || \
       ss    -tlnp 2>/dev/null | grep -q ":$_p "; then
      _compat_warn "Port $_p already in use"
      _port_conflicts=$((_port_conflicts + 1))
    fi
  done
  [ "$_port_conflicts" = "0" ] && _compat_ok "No port conflicts on ClashForge ports"

  # ── Existing OpenClash / Clash ─────────────────────────────────────────────
  printf "\n[Conflicts — Existing Clash/OpenClash]\n"
  _conflicts=0
  if command -v opkg >/dev/null 2>&1 && opkg status luci-app-openclash 2>/dev/null | grep -q "^Package:"; then
    _compat_warn "luci-app-openclash installed — run: clashforgectl openclash --kill"
    _conflicts=$((_conflicts + 1))
  fi
  for _svc in openclash clash; do
    if [ -f "/etc/init.d/$_svc" ]; then
      _compat_warn "/etc/init.d/$_svc exists — may conflict"
      _conflicts=$((_conflicts + 1))
    fi
  done
  for _bin in /usr/bin/clash /usr/sbin/clash /usr/bin/openclash; do
    if [ -f "$_bin" ]; then
      _compat_warn "Binary $_bin found — may conflict"
      _conflicts=$((_conflicts + 1))
    fi
  done
  [ "$_conflicts" = "0" ] && _compat_ok "No conflicting Clash/OpenClash installation"

  # ── Internet connectivity ──────────────────────────────────────────────────
  printf "\n[Internet Connectivity]\n"
  _net_ok=0
  for _host in 8.8.8.8 1.1.1.1 114.114.114.114; do
    if ping -c 1 -W 3 "$_host" >/dev/null 2>&1; then
      _compat_ok "Ping to $_host succeeded"
      _net_ok=1
      break
    fi
  done
  [ "$_net_ok" = "0" ] && _compat_warn "Cannot reach external IPs — check WAN connection"

  _gh_ok=0
  if command -v curl >/dev/null 2>&1; then
    curl -sf --max-time 8 -A "clashforgectl-compat/1.0" \
         "https://github.com" -o /dev/null 2>/dev/null && _gh_ok=1 || true
  elif command -v wget >/dev/null 2>&1; then
    wget -q --timeout=8 --user-agent="clashforgectl-compat/1.0" \
         -O /dev/null "https://github.com" 2>/dev/null && _gh_ok=1 || true
  fi
  if [ "$_gh_ok" = "1" ]; then
    _compat_ok "github.com reachable — direct download will work"
  else
    _compat_warn "github.com not reachable — use --mirror flag with: clashforgectl upgrade --mirror ..."
  fi

  # ── Summary ────────────────────────────────────────────────────────────────
  printf "\n═══════════════════════════════════════════════════════\n"
  printf "  Result: %s passed  %s warnings  %s failed\n" "$_pass" "$_warn" "$_fail"
  printf "═══════════════════════════════════════════════════════\n"
  if [ "$_fail" -gt 0 ]; then
    printf "  [✗] Compatibility check FAILED — ClashForge may not install or run correctly\n"
    printf "\n"
    return 1
  elif [ "$_warn" -gt 0 ]; then
    printf "  [!] Check passed with warnings — review items above before installing\n"
  else
    printf "  [✓] All checks passed — ready to install ClashForge\n"
  fi
  printf "\n"
}

# ══════════════════════════════════════════════════════════════════════════════
# SUBCOMMAND: flush-dns
#
# Flush dnsmasq DNS cache by sending SIGHUP to the dnsmasq process.
# If the Mihomo core is running, also clears the fake-ip mapping cache via the
# Mihomo API (DELETE /cache/fakeip).
# ══════════════════════════════════════════════════════════════════════════════
cmd_flush_dns() {
  step "Flushing DNS cache"

  # ── dnsmasq ────────────────────────────────────────────────────────────────
  _dnsmasq_pid="$(pidof dnsmasq 2>/dev/null | awk '{print $1}')"
  if [ -z "$_dnsmasq_pid" ]; then
    _dnsmasq_pid="$(pgrep -x dnsmasq 2>/dev/null | head -1)"
  fi

  if [ -n "$_dnsmasq_pid" ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
      warn "dry-run: would send SIGHUP to dnsmasq (pid $_dnsmasq_pid)"
    else
      kill -HUP "$_dnsmasq_pid" \
        && ok "dnsmasq cache flushed (SIGHUP → pid $_dnsmasq_pid)" \
        || warn "Failed to send SIGHUP to dnsmasq (pid $_dnsmasq_pid)"
    fi
  elif [ -f /etc/init.d/dnsmasq ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
      warn "dry-run: would run /etc/init.d/dnsmasq reload"
    else
      /etc/init.d/dnsmasq reload \
        && ok "dnsmasq reloaded via init script (cache cleared)" \
        || warn "dnsmasq reload failed"
    fi
  else
    warn "dnsmasq not found or not running — skipping dnsmasq flush"
  fi

  # ── Mihomo fake-ip cache ───────────────────────────────────────────────────
  _cf_cfg="/etc/metaclash/config.toml"
  _api_port="9090"
  if [ -f "$_cf_cfg" ]; then
    _parsed="$(grep -m1 'mihomo_api' "$_cf_cfg" | grep -o '[0-9]*$')"
    [ -n "$_parsed" ] && _api_port="$_parsed"
  fi

  _core_pid="$(pgrep -f 'mihomo-clashforge' 2>/dev/null | head -1)"
  if [ -n "$_core_pid" ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
      warn "dry-run: would DELETE http://127.0.0.1:${_api_port}/cache/fakeip"
    else
      _resp="$(curl -sS --max-time 3 -X DELETE \
        "http://127.0.0.1:${_api_port}/cache/fakeip" 2>/dev/null || true)"
      ok "Mihomo fake-ip cache flushed (api :${_api_port}, response: ${_resp:-<empty>})"
    fi
  else
    log "Mihomo core not running — skipping fake-ip cache flush"
  fi

  printf "\n"
}

# ══════════════════════════════════════════════════════════════════════════════
# NETDIAG — local network diagnostic suite (runs directly on the router, talks
# to the local ClashForge API at 127.0.0.1; no SSH/SCP needed). This is the
# router-side counterpart to the Windows-side `netdiag` action in
# clashforgectl.ps1 — that one probes the router from the client's vantage
# point over the LAN; this one diagnoses from the router's own local vantage
# point. No jq/real JSON parser is available on BusyBox ash, so all field
# extraction below is crude grep/awk/sed, matching this file's existing style
# (see _check_ip()/_tags_from_json() above).
# ══════════════════════════════════════════════════════════════════════════════

# _jstr <json> <key>    -> string value of "key":"value"
_jstr()   { printf '%s' "$1" | grep -o "\"$2\":\"[^\"]*\"" | head -1 | cut -d'"' -f4; }
# _jraw <json> <key>    -> raw (bool/number) value of "key":value
_jraw()   { printf '%s' "$1" | grep -o "\"$2\":[A-Za-z0-9_.+-]*" | head -1 | cut -d: -f2; }
# _jafter <json> <marker> -> substring of <json> after the first occurrence of <marker>
_jafter() { printf '%s' "$1" | sed "s/.*$2//"; }

_nd_get() {
  _path="$1"; _timeout="${2:-8}"
  if command -v curl >/dev/null 2>&1; then
    curl -sS --max-time "$_timeout" -A "clashforgectl-netdiag/1.0" "${NETDIAG_API}${_path}" 2>/dev/null || true
  else
    wget -qO- -T "$_timeout" -U "clashforgectl-netdiag/1.0" "${NETDIAG_API}${_path}" 2>/dev/null || true
  fi
}

_nd_post() {
  _path="$1"
  if command -v curl >/dev/null 2>&1; then
    curl -sS --max-time 20 -X POST -A "clashforgectl-netdiag/1.0" "${NETDIAG_API}${_path}" 2>/dev/null || true
  else
    wget -qO- -T 20 --method=POST -U "clashforgectl-netdiag/1.0" "${NETDIAG_API}${_path}" 2>/dev/null || true
  fi
}

_nd_delete() {
  _path="$1"
  if command -v curl >/dev/null 2>&1; then
    curl -sS --max-time 15 -X DELETE -A "clashforgectl-netdiag/1.0" "${NETDIAG_API}${_path}" 2>/dev/null || true
  else
    wget -qO- -T 15 --method=DELETE -U "clashforgectl-netdiag/1.0" "${NETDIAG_API}${_path}" 2>/dev/null || true
  fi
}

# _nd_show_status -> prints clashforge/mihomo/dns/tproxy state from /health/check
# Returns 0 if mihomo is ok, 1 otherwise.
_nd_show_status() {
  _hc_json="$(_nd_get /health/check)"
  if [ -z "$_hc_json" ]; then
    warn "无法连接本机 ClashForge API (${NETDIAG_API})"
    return 1
  fi
  _cf_block="$(_jafter "$_hc_json" '"clashforge":')"
  _cf_state="$(_jstr "$_cf_block" state)"
  _cf_ok="$(_jraw "$_cf_block" ok)"
  _mh_block="$(_jafter "$_hc_json" '"mihomo":')"
  _mh_state="$(_jstr "$_mh_block" state)"
  _mh_ok="$(_jraw "$_mh_block" ok)"
  _dns_block="$(_jafter "$_hc_json" '"dns":')"
  _dns_active="$(_jraw "$_dns_block" active)"
  _tp_block="$(_jafter "$_hc_json" '"transparent_proxy":')"
  _tp_active="$(_jraw "$_tp_block" active)"

  printf "  ClashForge : state=%s ok=%s\n" "${_cf_state:-?}" "${_cf_ok:-?}"
  printf "  mihomo     : state=%s ok=%s\n" "${_mh_state:-?}" "${_mh_ok:-?}"
  printf "  dns        : active=%s\n"      "${_dns_active:-?}"
  printf "  tproxy     : active=%s\n"      "${_tp_active:-?}"

  [ "$_mh_ok" = "true" ] && return 0
  return 1
}

_nd_start_mihomo() {
  log "POST /core/start"
  _nd_post /core/start >/dev/null
  log "等待 mihomo 就绪 (最多 40s)..."
  _i=0
  while [ "$_i" -lt 20 ]; do
    sleep 2
    _hc="$(_nd_get /health/check)"
    _mh_block="$(_jafter "$_hc" '"mihomo":')"
    _mh_ok="$(_jraw "$_mh_block" ok)"
    if [ "$_mh_ok" = "true" ]; then
      ok "mihomo 已就绪"
      return 0
    fi
    _i=$((_i + 1))
  done
  warn "40s 超时，mihomo 未就绪"
  return 1
}

# _nd_config_snapshot <save_dir> -> prints + saves config/active-source/subscriptions/mihomo-yaml
_nd_config_snapshot() {
  _save_dir="$1"

  _cfg_json="$(_nd_get /config)"
  [ -n "$_cfg_json" ] && printf '%s' "$_cfg_json" > "${_save_dir}/cf_config.json"

  _net_block="$(_jafter "$_cfg_json" '"network":')"
  _mode="$(_jstr "$_net_block" mode)"
  _tun_block="$(_jafter "$_net_block" '"tun":')"
  _tun_stack="$(_jstr "$_tun_block" stack)"
  _tun_auto_route="$(_jraw "$_tun_block" auto_route)"

  _dns_block="$(_jafter "$_cfg_json" '"dns":')"
  _dns_mode="$(_jstr "$_dns_block" mode)"
  _dns_strategy="$(_jstr "$_dns_block" strategy)"

  _ports_block="$(_jafter "$_cfg_json" '"ports":')"
  _p_http="$(_jraw "$_ports_block" http)"
  _p_socks="$(_jraw "$_ports_block" socks)"
  _p_mixed="$(_jraw "$_ports_block" mixed)"
  _p_tproxy="$(_jraw "$_ports_block" tproxy)"
  _p_dns="$(_jraw "$_ports_block" dns)"
  _p_api="$(_jraw "$_ports_block" mihomo_api)"

  _core_block="$(_jafter "$_cfg_json" '"core":')"
  _auto_start_core="$(_jraw "$_core_block" auto_start_core)"

  printf "  网络模式 : %s" "${_mode:-?}"
  [ "$_mode" = "tun" ] && printf "  stack=%s auto_route=%s" "${_tun_stack:-?}" "${_tun_auto_route:-?}"
  printf "\n"
  printf "  DNS 模式 : %s  策略=%s  端口=%s\n" "${_dns_mode:-?}" "${_dns_strategy:-?}" "${_p_dns:-?}"
  printf "  端  口   : http=%s socks=%s mixed=%s tproxy=%s mihomo_api=%s\n" \
    "${_p_http:-?}" "${_p_socks:-?}" "${_p_mixed:-?}" "${_p_tproxy:-?}" "${_p_api:-?}"
  printf "  auto_start_core=%s\n" "${_auto_start_core:-?}"

  _as_json="$(_nd_get /config/active-source)"
  [ -n "$_as_json" ] && printf '%s' "$_as_json" > "${_save_dir}/active_source.json"
  _as_type="$(_jstr "$_as_json" type)"
  if [ -n "$_as_type" ]; then
    if [ "$_as_type" = "subscription" ]; then
      printf "  活跃来源 : 订阅: %s (id=%s)\n" "$(_jstr "$_as_json" sub_name)" "$(_jstr "$_as_json" sub_id)"
    else
      printf "  活跃来源 : 文件: %s\n" "$(_jstr "$_as_json" filename)"
    fi
  else
    printf "  活跃来源 : (未配置)\n"
  fi

  _subs_json="$(_nd_get /subscriptions)"
  [ -n "$_subs_json" ] && printf '%s' "$_subs_json" > "${_save_dir}/subscriptions.json"
  _subs_count=$(printf '%s' "$_subs_json" | grep -o '"id":' | wc -l)
  printf "  订阅数量 : %s\n" "$_subs_count"

  _mc_json="$(_nd_get /config/mihomo)"
  _mc_content="$(printf '%s' "$_mc_json" | sed -n 's/.*"content":"\(.*\)"}$/\1/p')"
  if [ -n "$_mc_content" ]; then
    printf '%s' "$_mc_content" | sed 's/\\n/\n/g; s/\\"/"/g' > "${_save_dir}/mihomo_config.yaml"
    _yaml_lines=$(wc -l < "${_save_dir}/mihomo_config.yaml" 2>/dev/null || echo 0)
    printf "  mihomo YAML: %s 行  (已保存 mihomo_config.yaml)\n" "$_yaml_lines"
  else
    printf "  mihomo YAML: (未生成或为空)\n"
  fi
}

# _nd_prescan_logs -> warns about + optionally clears pre-existing log buffers
# before the diagnostic run starts, so they don't pollute attribution.
_nd_prescan_logs() {
  step "路由器现存日志扫描（诊断开始前）"
  _svc="$(_nd_get "/service-log?lines=5000")"
  _req="$(_nd_get "/logs?limit=5000")"
  _svc_cnt=$(printf '%s' "$_svc" | grep -o '"time"' | wc -l)
  _req_cnt=$(printf '%s' "$_req" | grep -o '"ts":' | wc -l)
  log "当前服务日志条目(近似): $_svc_cnt"
  log "当前请求日志条目: $_req_cnt"

  if [ "$_svc_cnt" = "0" ] && [ "$_req_cnt" = "0" ]; then
    ok "无历史日志，无需清理"
    return 0
  fi

  if [ "$YES" = "1" ]; then
    _do_clear=1
  else
    printf "[clashforge] 检测到历史日志，可能干扰本轮诊断归因。清理后再开始？[y/N] "
    read -r _reply
    case "$_reply" in y|Y|yes|YES) _do_clear=1 ;; *) _do_clear=0 ;; esac
  fi

  if [ "$_do_clear" = "1" ]; then
    if [ "$DRY_RUN" = "1" ]; then
      warn "dry-run: 将清理 service-log 与 logs"
    else
      _nd_delete /service-log >/dev/null
      _nd_delete /logs >/dev/null
      ok "已清理"
    fi
  else
    log "保留现有日志，继续..."
  fi
}

# _nd_probe_suite <save_dir> -> ping/dns/http/egress-ip/health/overview-probes
_nd_probe_suite() {
  _save_dir="$1"

  step "Ping"
  for _t in 8.8.8.8 114.114.114.114; do
    if ping -c 1 -W 2 "$_t" >/dev/null 2>&1; then
      printf "  %-16s : OK\n" "$_t"
    else
      printf "  %-16s : FAIL\n" "$_t"
    fi
  done

  step "DNS 解析"
  for _d in google.com github.com openai.com taobao.com music.163.com baidu.com; do
    _ip="$(nslookup "$_d" 2>/dev/null | awk '/^Address/{a=$NF} END{print a}' | grep -v ':')"
    if [ -n "$_ip" ]; then
      case "$_ip" in
        198.18.*|198.19.*|28.18.*|29.18.*) printf "  %-16s : %s [fake-ip]\n" "$_d" "$_ip" ;;
        *)                 printf "  %-16s : %s\n" "$_d" "$_ip" ;;
      esac
    else
      printf "  %-16s : FAIL\n" "$_d"
    fi
  done

  step "访问检查"
  _nd_check_url() {
    _label="$1"; _url="$2"
    if command -v curl >/dev/null 2>&1; then
      _code="$(curl -sSL --max-time 12 -A "clashforgectl-netdiag/1.0" -o /dev/null -w "%{http_code}" "$_url" 2>/dev/null)"
    else
      _code="$(wget -qO/dev/null -T 12 --server-response "$_url" 2>&1 | awk '/HTTP\//{c=$2} END{print c}')"
    fi
    [ -z "$_code" ] && _code="000"
    if printf '%s' "$_code" | grep -qE '^[23][0-9][0-9]$'; then
      printf "  %-20s : OK   HTTP %s\n" "$_label" "$_code"
    else
      printf "  %-20s : FAIL HTTP %s\n" "$_label" "$_code"
    fi
  }
  _nd_check_url "taobao.com"        "https://www.taobao.com"
  _nd_check_url "music.163.com"     "https://music.163.com"
  _nd_check_url "github.com"        "https://github.com"
  _nd_check_url "google.com"        "https://www.google.com"
  _nd_check_url "chat.openai.com"   "https://chat.openai.com"
  _nd_check_url "gemini.google.com" "https://gemini.google.com"

  step "出口 IP"
  _nd_check_ip() {
    _label="$1"; _url="$2"; _kip="$3"; _kloc="$4"
    if command -v curl >/dev/null 2>&1; then
      _body="$(curl -sSL --max-time 8 -A "clashforgectl-netdiag/1.0" "$_url" 2>/dev/null)"
    else
      _body="$(wget -qO- -T 8 -U "clashforgectl-netdiag/1.0" "$_url" 2>/dev/null)"
    fi
    if [ -z "$_body" ]; then
      printf "  %-10s : FAIL\n" "$_label"
      return
    fi
    _ip="$(_jstr "$_body" "$_kip")"
    _loc=""
    [ -n "$_kloc" ] && _loc="$(_jstr "$_body" "$_kloc")"
    if [ -n "$_ip" ]; then
      printf "  %-10s : %s  %s\n" "$_label" "$_ip" "$_loc"
    else
      printf "  %-10s : FAIL (无法解析)\n" "$_label"
    fi
  }
  _nd_check_ip "IP.SB"  "https://api.ip.sb/geoip"                            "ip"    "country"
  _nd_check_ip "ipify"  "https://api.ipify.org?format=json"                  "ip"    ""
  _nd_check_ip "ip-api" "http://ip-api.com/json?fields=query,isp,country"    "query" "country"

  step "路由器健康检查"
  _nd_show_status

  step "路由器侧探测 (/overview/probes)"
  _op_json="$(_nd_get /overview/probes 15)"
  if [ -n "$_op_json" ]; then
    printf '%s' "$_op_json" > "${_save_dir}/overview_probes.json"
    _op_ok=$(printf '%s' "$_op_json" | grep -o '"ok":true' | wc -l)
    _op_fail=$(printf '%s' "$_op_json" | grep -o '"ok":false' | wc -l)
    printf "  ip_checks + access_checks: ok=%s fail=%s  (已保存 overview_probes.json)\n" "$_op_ok" "$_op_fail"
  else
    warn "/overview/probes 请求失败"
  fi
}

# _nd_manage_reports <base_dir> <current_run_dir> -> prune oldest run_* dirs past 5MB
_nd_manage_reports() {
  _base="$1"; _current="$2"
  [ -d "$_base" ] || return 0

  _total_kb=$(du -sk "$_base" 2>/dev/null | awk '{print $1}')
  [ -z "$_total_kb" ] && _total_kb=0
  log "本地诊断报告总大小: ${_total_kb} KB"

  _threshold_kb=5120
  if [ "$_total_kb" -le "$_threshold_kb" ]; then
    ok "未超过 5MB 阈值，无需清理"
    return 0
  fi

  warn "总大小超过 5MB 阈值"
  _dirs="$(ls -1 "$_base" 2>/dev/null | grep '^run_' | sort)"

  if [ "$YES" = "1" ] || [ "$DRY_RUN" = "1" ]; then
    _do_clean=1
  else
    printf "[clashforge] 是否删除最早的报告直至总量低于 5MB？（本次运行不会被删除）[y/N] "
    read -r _reply
    case "$_reply" in y|Y|yes|YES) _do_clean=1 ;; *) _do_clean=0 ;; esac
  fi
  if [ "$_do_clean" != "1" ]; then
    log "保留所有记录"
    return 0
  fi

  for _d in $_dirs; do
    [ "$_total_kb" -le "$_threshold_kb" ] && break
    [ "${_base}/${_d}" = "$_current" ] && continue
    if [ "$DRY_RUN" = "1" ]; then
      warn "dry-run: 将删除 ${_base}/${_d}"
      continue
    fi
    _sz=$(du -sk "${_base}/${_d}" 2>/dev/null | awk '{print $1}')
    rm -rf "${_base}/${_d}"
    _total_kb=$((_total_kb - ${_sz:-0}))
    ok "已删除 ${_d}"
  done
}

cmd_netdiag() {
  set +e   # this is a best-effort diagnostic suite: individual probe/API
           # failures must not abort the whole run (see _do_diag for the
           # same convention used by cmd_diag)

  _nd_ts="$(date +%Y%m%d_%H%M%S)"
  _nd_dir="${NETDIAG_DIR}/run_${_nd_ts}"
  mkdir -p "$_nd_dir"

  printf "\n"
  printf "════════════════════════════════════════════════════════\n"
  printf "  ClashForge 网络诊断 (本机/路由器侧)\n"
  printf "  报告目录: %s\n" "$_nd_dir"
  printf "════════════════════════════════════════════════════════\n"

  _nd_prescan_logs

  step "路由器当前状态"
  if _nd_show_status; then
    _mh_running=0
  else
    _mh_running=1
  fi

  _started_mihomo=0
  if [ "$_mh_running" != "0" ]; then
    warn "mihomo 当前未运行"
    if [ "$YES" = "1" ]; then
      _start_choice=1
    else
      printf "[clashforge] [1] 启动 mihomo 后诊断  [2] 跳过启动直接诊断  选择 [1/2]: "
      read -r _start_choice
    fi
    if [ "$_start_choice" = "1" ]; then
      if [ "$DRY_RUN" = "1" ]; then
        warn "dry-run: 将启动 mihomo"
      else
        if _nd_start_mihomo; then
          _started_mihomo=1
        fi
      fi
    else
      log "跳过启动，继续诊断..."
    fi
  fi

  step "配置快照"
  _nd_config_snapshot "$_nd_dir"

  _nd_probe_suite "$_nd_dir"

  step "本轮诊断文件"
  for _f in cf_config.json active_source.json subscriptions.json mihomo_config.yaml overview_probes.json; do
    if [ -f "${_nd_dir}/${_f}" ]; then
      _sz=$(du -k "${_nd_dir}/${_f}" 2>/dev/null | awk '{print $1}')
      printf "  [x] %-22s %s KB\n" "$_f" "${_sz:-0}"
    else
      printf "  [ ] %-22s (未生成)\n" "$_f"
    fi
  done

  if [ "$_started_mihomo" = "1" ]; then
    if [ "$YES" = "1" ]; then
      _restore_choice=1
    else
      printf "[clashforge] 本次启动了 mihomo。[1] 还原(停止) [2] 保持运行  选择 [1/2]: "
      read -r _restore_choice
    fi
    if [ "$_restore_choice" = "1" ]; then
      if [ "$DRY_RUN" = "1" ]; then
        warn "dry-run: 将停止 mihomo"
      else
        _nd_post /core/stop >/dev/null
        ok "mihomo 已停止"
      fi
    else
      log "mihomo 保持运行"
    fi
  fi

  step "清理路由器日志缓冲（本地副本已保存）"
  if [ "$DRY_RUN" = "1" ]; then
    warn "dry-run: 将清理 service-log 与 logs"
  else
    _nd_delete /service-log >/dev/null
    _nd_delete /logs >/dev/null
    ok "已清理"
  fi

  step "本地诊断报告管理"
  _nd_manage_reports "$NETDIAG_DIR" "$_nd_dir"

  printf "\n"
  ok "诊断完成，报告目录: $_nd_dir"
}

# ══════════════════════════════════════════════════════════════════════════════
# MAIN DISPATCHER
# ══════════════════════════════════════════════════════════════════════════════
case "$SUBCOMMAND" in
  status)         cmd_status    ;;
  stop)           cmd_stop      ;;
  reset)          cmd_reset     ;;
  upgrade)        cmd_upgrade   ;;
  check)          cmd_check     ;;
  uninstall)      cmd_uninstall ;;
  diag)           cmd_diag      ;;
  openclash)      cmd_openclash ;;
  compat)         cmd_compat    ;;
  flush-dns)      cmd_flush_dns ;;
  netdiag)        cmd_netdiag   ;;
  help|--help|-h) usage; exit 0 ;;
  *) die "Unknown subcommand: '$SUBCOMMAND'  (run clashforgectl --help for usage)" ;;
esac
# clashforgectl: upgrade-dependencies-v1
