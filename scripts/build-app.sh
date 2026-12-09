#!/bin/zsh
set -euo pipefail
TASK_ROOT="${0:A:h:h}"
cd "$TASK_ROOT"
CONFIGURATION="${1:-debug}"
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
swift build -c "$CONFIGURATION" --product Sayzen "${SWIFT_FLAGS[@]}"
PRODUCTS="$(swift build -c "$CONFIGURATION" --show-bin-path "${SWIFT_FLAGS[@]}")"
APP="$TASK_ROOT/dist/Sayzen.app"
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
# The keychain helper (native/keychain/) ships byte for byte as committed, already signed: macOS remembers
# keychain access by its code hash, so one approval lasts across updates. The app is signed around it, never it.
cp "$TASK_ROOT/build/keychain/sayzen-keychain" "$APP/Contents/MacOS/sayzen-keychain"
# Sign with the stable self-signed "Sayzen" identity from the login keychain when it is present. A stable
# identity keeps macOS permissions and future updates attached to the app across rebuilds, and is the one the
# keychain helper answers; ad-hoc signing ("-") changes identity on every build. Override with SAYZEN_SIGN_IDENTITY.
IDENTITY="${SAYZEN_SIGN_IDENTITY:-3A5A9AAABB4F9D1720F898D4E8805C75A7424076}"
if [[ "$IDENTITY" != "-" ]] && ! security find-identity -p codesigning | grep -q "$IDENTITY"; then
    # A release must carry the stable identity: an ad-hoc build would lose its permissions and Keychain access.
    if [[ "$CONFIGURATION" == "release" ]]; then print -u2 "Signing identity $IDENTITY not found; refusing to sign a release ad-hoc."; exit 1; fi
    print "Signing identity $IDENTITY not found; signing ad-hoc."
    IDENTITY="-"
fi
# Hardened runtime: no injected libraries, no debugger attachment, no DYLD_ overrides. The microphone and
# Calendars (EventKit) are declared in the entitlements; Sayzen uses no JIT or unsigned libraries.
# Sparkle's helpers are signed inside out, as its documentation describes, all with the same identity as the app.
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
codesign --force --options runtime --sign "$IDENTITY" "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
codesign --force --options runtime --sign "$IDENTITY" --preserve-metadata=entitlements "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
codesign --force --options runtime --sign "$IDENTITY" "$SPARKLE/Versions/B/Autoupdate"
codesign --force --options runtime --sign "$IDENTITY" "$SPARKLE/Versions/B/Updater.app"
codesign --force --options runtime --sign "$IDENTITY" "$SPARKLE"
codesign --force --options runtime --sign "$IDENTITY" --entitlements "$TASK_ROOT/Resources/Sayzen.entitlements" "$APP"
SIGNATURE="$(codesign --display --verbose=2 "$APP" 2>&1)"
[[ "$SIGNATURE" == *"(runtime)"* ]] || { print -u2 "The app was not signed with the hardened runtime."; exit 1; }
print "Built $APP"
