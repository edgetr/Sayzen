#!/bin/zsh
set -euo pipefail
TASK_ROOT="${0:A:h:h}"
cd "$TASK_ROOT"
CONFIGURATION="${1:-debug}"
# Resolve a valid Apple signing identity up front (ignoring expired and untrusted certificates) so release builds
# fail fast when no Developer ID Application certificate is installed. Releases require a valid "Developer ID
# Application" identity (or an explicit SAYZEN_SIGN_IDENTITY); debug builds prefer "Apple Development", then
# "Developer ID Application", falling back to ad-hoc ("-") for contributors without an Apple certificate. Optional
# SAYZEN_TEAM_ID narrows matching when multiple identities exist.
VALID_IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
pick_identity() {
    local prefix="$1"
    /usr/bin/python3 - "$prefix" "${SAYZEN_TEAM_ID:-}" "$VALID_IDENTITIES" <<'PY'
import re, sys
prefix, team_id, text = sys.argv[1], sys.argv[2], sys.argv[3]
matches = []
for m in re.finditer(r'^\s*\d+\)\s+([0-9A-F]{40})\s+"([^"]+)"', text, re.M):
    sha1, name = m.group(1), m.group(2)
    if not name.startswith(prefix):
        continue
    if team_id and f"({team_id})" not in name:
        continue
    matches.append((sha1, name))
if len(matches) == 1:
    print(matches[0][0])
elif len(matches) > 1:
    names = ", ".join(name for _, name in matches)
    print(f"Multiple \"{prefix}\" signing identities found ({names}); set SAYZEN_SIGN_IDENTITY or SAYZEN_TEAM_ID.", file=sys.stderr)
    sys.exit(2)
PY
}
IDENTITY=""
if [[ -n "${SAYZEN_SIGN_IDENTITY:-}" ]]; then
    IDENTITY="$SAYZEN_SIGN_IDENTITY"
    if [[ "$IDENTITY" == "-" ]]; then
        if [[ "$CONFIGURATION" == "release" ]]; then print -u2 "Refusing to sign a release ad-hoc."; exit 1; fi
    elif ! print -r -- "$VALID_IDENTITIES" | grep -Fq "$IDENTITY"; then
        if [[ "$CONFIGURATION" == "release" ]]; then print -u2 "Valid signing identity \"$IDENTITY\" not found; refusing to sign a release ad-hoc."; exit 1; fi
        print "Valid signing identity \"$IDENTITY\" not found; signing ad-hoc."
        IDENTITY="-"
    fi
elif [[ "$CONFIGURATION" == "release" ]]; then
    IDENTITY="$(pick_identity "Developer ID Application:")"
    if [[ -z "$IDENTITY" ]]; then
        print -u2 'No valid "Developer ID Application" signing identity found in the Keychain. Install a Developer ID Application certificate (or pass SAYZEN_SIGN_IDENTITY for a local test build).'
        exit 1
    fi
else
    IDENTITY="$(pick_identity "Apple Development:")"
    if [[ -z "$IDENTITY" ]]; then
        IDENTITY="$(pick_identity "Developer ID Application:")"
    fi
    if [[ -z "$IDENTITY" ]]; then
        print "No valid Apple signing identity found; signing ad-hoc."
        IDENTITY="-"
    fi
fi
# The interface pages (web/) build into Resources/Web/app. SAYZEN_SKIP_WEB_BUILD=1 reuses the last build.
# A release installs exactly what the lockfile names every time: a node_modules folder left by earlier work
# can hold other versions. Other builds install only when the folder is missing.
if [[ -d "$TASK_ROOT/web" && -z "${SAYZEN_SKIP_WEB_BUILD:-}" ]]; then
    ( cd "$TASK_ROOT/web" && { [[ "$CONFIGURATION" != "release" && -d node_modules ]] || npm ci; } && npm run build )
fi
# The browser dev bridge (Sources/Sayzen/DevBridgeServer.swift) is compiled in only on request; never ship it.
SWIFT_FLAGS=()
if [[ -n "${SAYZEN_WITH_DEV_BRIDGE:-}" ]]; then SWIFT_FLAGS=(-Xswiftc -DSAYZEN_DEV_BRIDGE); print "Including the dev bridge."; fi
if [[ "${SAYZEN_WITH_DIAGNOSTICS:-}" == 1 ]]; then SWIFT_FLAGS+=(-Xswiftc -DSAYZEN_DIAGNOSTICS); fi
APP="$TASK_ROOT/dist/Sayzen.app"
if [[ "${SAYZEN_MEET_LAB:-}" == 1 ]]; then
    [[ "$CONFIGURATION" == debug ]] || { print -u2 "The Meet lab requires a debug build."; exit 1; }
    SWIFT_FLAGS+=(-Xswiftc -DSAYZEN_MEET_LAB)
    APP="$TASK_ROOT/dist/MeetLab.app"
fi
swift build -c "$CONFIGURATION" --product Sayzen "${SWIFT_FLAGS[@]}"
PRODUCTS="$(swift build -c "$CONFIGURATION" --show-bin-path "${SWIFT_FLAGS[@]}")"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$PRODUCTS/Sayzen" "$APP/Contents/MacOS/Sayzen"
cp "$TASK_ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
# A test update (scripts/test-update.mjs) carries a build number above the installed one, e.g. 1.0.0.2.
if [[ -n "${SAYZEN_BUILD_VERSION:-}" ]]; then
    [[ "$SAYZEN_BUILD_VERSION" =~ ^[0-9]+(\.[0-9]+){2,3}$ ]] || { print -u2 "SAYZEN_BUILD_VERSION must look like 1.0.0.2"; exit 1; }
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $SAYZEN_BUILD_VERSION" "$APP/Contents/Info.plist"
fi
# Sayzen's Google sign-in client (Settings › Connections: Gmail, Google Calendar, Drive), from the owner's Google
# Cloud project: SAYZEN_GOOGLE_CLIENT_ID and SAYZEN_GOOGLE_CLIENT_SECRET, or the JSON Google's console downloads at
# ~/.config/sayzen/google-oauth.json. It never goes into the repository; without it Google's connections say so.
GOOGLE_OAUTH="${SAYZEN_GOOGLE_OAUTH_FILE:-$HOME/.config/sayzen/google-oauth.json}"
if [[ -z "${SAYZEN_GOOGLE_CLIENT_ID:-}" && -f "$GOOGLE_OAUTH" ]]; then
    GOOGLE_FIELD='import json,sys; d=json.load(open(sys.argv[1])); d=d.get("installed",d); print(d.get(sys.argv[2],""))'
    SAYZEN_GOOGLE_CLIENT_ID="$(/usr/bin/python3 -c "$GOOGLE_FIELD" "$GOOGLE_OAUTH" client_id)"
    SAYZEN_GOOGLE_CLIENT_SECRET="$(/usr/bin/python3 -c "$GOOGLE_FIELD" "$GOOGLE_OAUTH" client_secret)"
fi
if [[ -n "${SAYZEN_GOOGLE_CLIENT_ID:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Add :SayzenGoogleClientID string $SAYZEN_GOOGLE_CLIENT_ID" "$APP/Contents/Info.plist"
    [[ -z "${SAYZEN_GOOGLE_CLIENT_SECRET:-}" ]] || /usr/libexec/PlistBuddy -c "Add :SayzenGoogleClientSecret string $SAYZEN_GOOGLE_CLIENT_SECRET" "$APP/Contents/Info.plist"
    print "Including the Google sign-in client."
fi
# Sayzen's optional account, for shared notes (docs/ACCOUNT.md): Clerk's Frontend API, Sayzen's public OAuth client
# and the Convex deployment. All three are public values (no secret: the client is PKCE); they come from
# SAYZEN_CLERK_FRONTEND_API, SAYZEN_CLERK_CLIENT_ID and SAYZEN_CONVEX_URL, or ~/.config/sayzen/account.json. Without
# them Settings › Account says the account isn't set up, and everything else works.
ACCOUNT_FILE="${SAYZEN_ACCOUNT_FILE:-$HOME/.config/sayzen/account.json}"
if [[ -z "${SAYZEN_CLERK_FRONTEND_API:-}" && -f "$ACCOUNT_FILE" ]]; then
    ACCOUNT_FIELD='import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2],""))'
    SAYZEN_CLERK_FRONTEND_API="$(/usr/bin/python3 -c "$ACCOUNT_FIELD" "$ACCOUNT_FILE" clerk_frontend_api)"
    SAYZEN_CLERK_CLIENT_ID="$(/usr/bin/python3 -c "$ACCOUNT_FIELD" "$ACCOUNT_FILE" clerk_oauth_client_id)"
    SAYZEN_CONVEX_URL="$(/usr/bin/python3 -c "$ACCOUNT_FIELD" "$ACCOUNT_FILE" convex_url)"
fi
if [[ -n "${SAYZEN_CLERK_FRONTEND_API:-}" && -n "${SAYZEN_CLERK_CLIENT_ID:-}" && -n "${SAYZEN_CONVEX_URL:-}" ]]; then
    [[ "$SAYZEN_CLERK_FRONTEND_API" == https://* && "$SAYZEN_CONVEX_URL" == https://* && "$SAYZEN_CLERK_CLIENT_ID" =~ ^[A-Za-z0-9_.-]+$ ]] \
        || { print -u2 "The account's values must be HTTPS addresses and a plain client id."; exit 1; }
    /usr/libexec/PlistBuddy -c "Add :SayzenClerkFrontendAPI string $SAYZEN_CLERK_FRONTEND_API" "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :SayzenClerkClientID string $SAYZEN_CLERK_CLIENT_ID" "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :SayzenConvexURL string $SAYZEN_CONVEX_URL" "$APP/Contents/Info.plist"
    print "Including the account (shared notes): $SAYZEN_CONVEX_URL"
fi
# The first interface's brand file is no longer bundled; one an earlier build left in dist/ goes.
rm -f "$APP/Contents/Resources/brand.json"
# The native menus' words, in each interface language (MenuStrings.swift).
rm -rf "$APP/Contents/Resources/Menus"; mkdir -p "$APP/Contents/Resources/Menus"
for LANGUAGE in en; do cp "$TASK_ROOT/i18n/$LANGUAGE/menu.json" "$APP/Contents/Resources/Menus/$LANGUAGE.json"; done
cp "$TASK_ROOT/Resources/TrayIcon.png" "$APP/Contents/Resources/TrayIcon.png"
if [[ -f "$TASK_ROOT/Resources/AppIcon.icns" ]]; then
    cp "$TASK_ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi
rm -f "$APP/Contents/Resources/Assets.car"
cp "$TASK_ROOT/Resources/asset-manifest.json" "$APP/Contents/Resources/asset-manifest.json"
# Licence and third-party notices (Apache-2.0 §4 and dependencies' licences), read by Settings › About.
for NOTICE_FILE in LICENSE NOTICE THIRD_PARTY_NOTICES.md; do
    cp "$TASK_ROOT/$NOTICE_FILE" "$APP/Contents/Resources/$NOTICE_FILE"
done
# The pages are hashed builds of web/. --delete prunes superseded files, so the bundle holds exactly the current build.
[[ -f "$TASK_ROOT/Resources/Web/app/index.html" ]] || { print -u2 "Resources/Web/app is missing: build web/ first (cd web && npm run build)."; exit 1; }
mkdir -p "$APP/Contents/Resources/Web"
/usr/bin/rsync -a --delete "$TASK_ROOT/Resources/Web/" "$APP/Contents/Resources/Web/"
/usr/bin/rsync -a --delete "$TASK_ROOT/Resources/Sounds/" "$APP/Contents/Resources/Sounds/"
for RESOURCE in "$PRODUCTS"/*.bundle(N); do
    cp -R "$RESOURCE" "$APP/Contents/Resources/"
done
# Sparkle, the updater, ships as a framework next to the executable (the binary's rpath points here).
rm -rf "$APP/Contents/Frameworks"; mkdir -p "$APP/Contents/Frameworks"
ditto "$PRODUCTS/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
# Remove any leftover self-signed keychain helper from earlier builds; Developer ID Team IDs preserve Keychain access
# natively across updates, and an unsigned or self-signed helper binary would fail Apple notarization.
rm -f "$APP/Contents/MacOS/sayzen-keychain"
# Sparkle's helpers are signed inside out, as its documentation describes, all with the same identity as the app.
# Signed Apple builds use the hardened runtime (full library validation enabled; both Sayzen and Sparkle carry the
# same Apple Team ID) and a secure timestamp required for notarization. Ad-hoc debug fallbacks omit the hardened
# runtime because ad-hoc signatures carry no Team ID for library validation.
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
if [[ "$IDENTITY" == "-" ]]; then
    CODESIGN_FLAGS=(--force --timestamp=none --sign -)
else
    CODESIGN_FLAGS=(--force --options runtime --timestamp --sign "$IDENTITY")
fi
codesign "${CODESIGN_FLAGS[@]}" "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
codesign "${CODESIGN_FLAGS[@]}" --preserve-metadata=entitlements "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
codesign "${CODESIGN_FLAGS[@]}" "$SPARKLE/Versions/B/Autoupdate"
codesign "${CODESIGN_FLAGS[@]}" "$SPARKLE/Versions/B/Updater.app"
codesign "${CODESIGN_FLAGS[@]}" "$SPARKLE"
codesign "${CODESIGN_FLAGS[@]}" --entitlements "$TASK_ROOT/Resources/Sayzen.entitlements" "$APP"
codesign --verify --deep --strict "$APP"
if [[ "$IDENTITY" != "-" ]]; then
    SIGNATURE="$(codesign --display --verbose=2 "$APP" 2>&1)"
    [[ "$SIGNATURE" == *"(runtime)"* ]] || { print -u2 "The app was not signed with the hardened runtime."; exit 1; }
    [[ "$SIGNATURE" != *"TeamIdentifier=not set"* ]] || { print -u2 "The app signature carries no Team ID."; exit 1; }
fi
print "Built $APP"
