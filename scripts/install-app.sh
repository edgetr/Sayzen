#!/bin/zsh
# Installs the latest build into /Applications for daily use: builds it (unless SAYZEN_SKIP_BUILD=1),
# quits the running Sayzen, replaces /Applications/Sayzen.app and opens it again.
set -euo pipefail
TASK_ROOT="${0:A:h:h}"
cd "$TASK_ROOT"
[[ -n "${SAYZEN_SKIP_BUILD:-}" ]] || ./scripts/build-app.sh "${1:-debug}"
if pgrep -x Sayzen >/dev/null; then
    osascript -e 'tell application id "com.sayzen.mac" to quit' >/dev/null 2>&1 || true
    for _ in {1..50}; do pgrep -x Sayzen >/dev/null || break; sleep 0.1; done
    pgrep -x Sayzen >/dev/null && pkill -x Sayzen || true
fi
# Stage outside /Applications so no half-copied or oddly named bundle ever appears there (macOS registers apps
# as soon as they land, and a staged "Sayzen.app.new" could show up by that name), then move it in with one rename.
stage=$(mktemp -d "${TMPDIR:-/tmp}/sayzen-install.XXXXXX")
ditto "$TASK_ROOT/dist/Sayzen.app" "$stage/Sayzen.app"
rm -rf /Applications/Sayzen.app
mv "$stage/Sayzen.app" /Applications/Sayzen.app
rmdir "$stage"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSREGISTER" -f /Applications/Sayzen.app
# The Dock and Finder cache icons by bundle and version; refresh them so a new icon shows at once.
touch /Applications/Sayzen.app
rm -rf "$(getconf DARWIN_USER_CACHE_DIR)com.apple.dock.iconcache"
killall Dock 2>/dev/null || true
open /Applications/Sayzen.app
print "Installed /Applications/Sayzen.app"
