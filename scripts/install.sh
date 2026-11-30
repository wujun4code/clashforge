#!/bin/sh
# ClashForge remote-management CLI installer (macOS / Linux).
#
# This installs the `clashforgectl` remote-control CLI onto THIS machine
# (the one you SSH/manage routers *from*), as a system-level command on your
# PATH. It is not the router-side installer — see clashforgectl.sh for that
# (SSH into the router and run it there instead).
#
# Install only:
#   curl -fsSL https://dl.wei1xuan.com/install.sh | sh
#
# Install (or upgrade to latest) and immediately run a command — `sh -s --`
# forwards everything after `--` as positional args to the piped script:
#   curl -fsSL https://dl.wei1xuan.com/install.sh | sh -s -- --router 192.168.20.1 upgrade
#
# After installing, open a new terminal and `clashforgectl` works from any
# directory.
#
# To uninstall:
#   curl -fsSL https://dl.wei1xuan.com/uninstall.sh | sh

set -e

BASE_URL="https://dl.wei1xuan.com"
INSTALL_DIR="$HOME/.local/bin"
BIN_PATH="$INSTALL_DIR/clashforgectl"

log()  { printf '\033[36m[install]\033[0m %s\n' "$1"; }
die()  { printf '\033[31m[install] ERROR: %s\033[0m\n' "$1" >&2; exit 1; }

mkdir -p "$INSTALL_DIR"

VERSION=$(curl -fsSL --max-time 30 "$BASE_URL/version.txt") || die "Could not resolve release"
case "$VERSION" in ''|*[!A-Za-z0-9._-]*) die "Invalid release tag" ;; v[0-9]*) ;; *) die "Invalid release tag" ;; esac
url="$BASE_URL/releases/$VERSION"
store="$INSTALL_DIR/.clashforgectl-releases"
[ ! -L "$store" ] && [ ! -d "$BIN_PATH" ] || die "Unexpected install paths"
mkdir -p "$store"
pair=$(mktemp -d "$store/$VERSION.XXXXXX")
launcher=''
trap '[ -z "$pair" ] || rm -rf "$pair"; [ -z "$launcher" ] || rm -f "$launcher"' EXIT
trap 'exit 1' HUP INT TERM
for asset in clashforgectl clashforgectl.sh; do
    curl -fsSL --max-time 60 "$url/$asset" -o "$pair/$asset" || die "Download failed: $asset (current installation retained)"
done
[ "$(tail -n 1 "$pair/clashforgectl")" = '# clashforgectl: paired-client-v1' ] && bash -n "$pair/clashforgectl" || die "Incomplete CLI download"
[ "$(tail -n 1 "$pair/clashforgectl.sh")" = '# clashforgectl: upgrade-dependencies-v1' ] && sh -n "$pair/clashforgectl.sh" || die "Incomplete companion download"
curl -fsS --max-time 30 "https://api.github.com/repos/wujun4code/clashforge/releases/tags/$VERSION" -o "$pair/release.json" || die "Cannot obtain trusted release digests"
python3 - "$pair" "$VERSION" <<'PY' || die "Release verification failed (requires python3); previous CLI retained"
import hashlib, json, pathlib, sys
pair = pathlib.Path(sys.argv[1]); release = json.loads((pair / 'release.json').read_bytes())
if release.get('tag_name') != sys.argv[2]: sys.exit(1)
for name in ('clashforgectl', 'clashforgectl.sh'):
    digests = [a.get('digest') for a in release['assets'] if a.get('name') == name]
    if digests != ['sha256:' + hashlib.sha256((pair / name).read_bytes()).hexdigest()]: sys.exit(1)
PY
rm "$pair/release.json"
chmod +x "$pair/clashforgectl"
# Atomic publication: running launchers keep their original pair. Uninstall
# removes old generations; never switch two user-visible files independently.
launcher=$(mktemp "$INSTALL_DIR/.cf-launcher.XXXXXX")
printf '%s\n' '#!/bin/sh' 'exec "$(dirname "$0")/.clashforgectl-releases/'"${pair##*/}"'/clashforgectl" "$@"' > "$launcher"
chmod +x "$launcher"
complete=$pair; pair='' # never let interruption remove a published generation
mv -f "$launcher" "$BIN_PATH" || { rm -rf "$complete"; die "Could not publish CLI"; }
launcher=''

# Add ~/.local/bin to PATH for future shells if it isn't already there.
# Many distros already add it via /etc/profile.d — only touch rc files if needed.
case ":$PATH:" in
    *":$INSTALL_DIR:"*)
        log "$INSTALL_DIR is already on your PATH."
        ;;
    *)
        line='export PATH="$HOME/.local/bin:$PATH"'
        updated=""
        for rc in "$HOME/.bashrc" "$HOME/.zshrc" "$HOME/.profile"; do
            if [ -f "$rc" ] && ! grep -qF '.local/bin' "$rc" 2>/dev/null; then
                printf '\n# added by clashforgectl installer\n%s\n' "$line" >> "$rc"
                log "Added \$HOME/.local/bin to PATH in $rc"
                updated=1
            fi
        done
        if [ -z "$updated" ] && [ ! -f "$HOME/.bashrc" ] && [ ! -f "$HOME/.zshrc" ] && [ ! -f "$HOME/.profile" ]; then
            printf '%s\n' "$line" >> "$HOME/.profile"
            log "Created \$HOME/.profile with \$HOME/.local/bin on PATH"
        fi
        export PATH="$INSTALL_DIR:$PATH"
        ;;
esac

log "clashforgectl installed ✓ ($VERSION) — open a new terminal and run 'clashforgectl' from anywhere."
log "To uninstall: curl -fsSL https://dl.wei1xuan.com/uninstall.sh | sh"

if [ "$#" -gt 0 ]; then
    log "Running: clashforgectl $*"
    exec "$BIN_PATH" "$@"
fi
