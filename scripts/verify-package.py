#!/usr/bin/env python3
"""Checks dist/Sayzen.app against the working copies and Resources/asset-manifest.json.

The bundle must carry exactly the built pages (Resources/Web/app), the manifest's native assets and sounds with
their recorded hashes, and none of the leftover files listed below.

    scripts/build-app.sh && python3 scripts/verify-package.py
"""
import hashlib
import json
import plistlib
import sys
from pathlib import Path

root = Path(__file__).resolve().parent.parent
app = root / "dist/Sayzen.app"
resources = app / "Contents/Resources"
manifest = json.loads((root / "Resources/asset-manifest.json").read_text())


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def files(folder: Path) -> dict:
    return {str(path.relative_to(folder)): digest(path) for path in folder.rglob("*") if path.is_file() and path.name != ".DS_Store"}


problems = []

# Web: the bundle holds exactly the built pages, and every page the engine loads is present.
built, packaged = files(root / "Resources/Web"), files(resources / "Web")
if built != packaged:
    problems.append(f"Packaged web files differ from Resources/Web: {sorted(set(built) ^ set(packaged))[:10] or 'changed contents'}")
outside = sorted(path for path in packaged if not path.startswith("app/"))
if outside:
    problems.append(f"Web files outside app/: {outside[:10]}")
for page in manifest["web_pages"]:
    if page["page"] not in packaged:
        problems.append(f"Missing page: {page['page']}")

# Native assets and sounds: packaged bytes equal the working copy and the hash recorded in the manifest.
for asset in manifest["native_assets"] + manifest["audio_assets"]:
    source, bundled = root / asset["path"], app / asset["bundle_path"]
    if not bundled.is_file():
        problems.append(f"Missing {asset['bundle_path']}"); continue
    if digest(bundled) != digest(source):
        problems.append(f"Stale {asset['bundle_path']}")
    if digest(source) != asset["sha256"]:
        problems.append(f"{asset['path']} does not match the manifest hash; update Resources/asset-manifest.json")
if digest(resources / "asset-manifest.json") != digest(root / "Resources/asset-manifest.json"):
    problems.append("Stale asset-manifest.json")

# No leftover files or bridge code from before the pages were rewritten.
for path in resources.rglob("*"):
    name = path.name.lower()
    if name in {"assets.car", "tauri-shim.js", "overlay-adapter.js", "provider-settings.js", "toast-overlay.html"}:
        problems.append(f"Leftover file: {path.relative_to(app)}")
for path in [app / "Contents/MacOS/Sayzen", *(resources / "Web").rglob("*")]:
    if path.is_file():
        data = path.read_bytes().lower()
        for needle in [b"__tauri", b"tauri://"]:
            if needle in data:
                problems.append(f"{path.relative_to(app)} mentions {needle.decode()}")

# The keychain helper: the committed, signed binary, unchanged (native/keychain/build.sh).
helper, committed = app / "Contents/MacOS/sayzen-keychain", root / "build/keychain/sayzen-keychain"
if not helper.is_file():
    problems.append("Missing Contents/MacOS/sayzen-keychain")
elif digest(helper) != digest(committed):
    problems.append("Contents/MacOS/sayzen-keychain differs from build/keychain/sayzen-keychain")

# The native menus' words, as written in i18n/<language>/menu.json.
for language in ("en",):
    packaged_menu, source_menu = resources / f"Menus/{language}.json", root / f"i18n/{language}/menu.json"
    if not packaged_menu.is_file() or digest(packaged_menu) != digest(source_menu):
        problems.append(f"Contents/Resources/Menus/{language}.json is missing or differs from i18n/{language}/menu.json")

# Licence and third-party notices (Apache-2.0 §4 and dependencies' licences).
for notice in ("LICENSE", "NOTICE", "THIRD_PARTY_NOTICES.md"):
    packaged_notice, source_notice = resources / notice, root / notice
    if not packaged_notice.is_file() or digest(packaged_notice) != digest(source_notice):
        problems.append(f"Contents/Resources/{notice} is missing or differs from {notice}")

with (app / "Contents/Info.plist").open("rb") as stream:
    version = plistlib.load(stream)["CFBundleShortVersionString"]

if problems:
    print("\n".join(problems), file=sys.stderr)
    sys.exit(1)
print(f"Sayzen {version}: {len(packaged)} web files, {len(manifest['native_assets'])} native assets, "
      f"{len(manifest['audio_assets'])} sounds, notices and the keychain helper verified; no leftover files.")
