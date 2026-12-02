#!/usr/bin/env bash
# OPTIONAL: pre-inject PerAppProxy.dylib into a decrypted IPA so you can install
# the finished IPA directly with TrollStore / LiveContainer.
#
# You must supply the IPA URL yourself. This project does NOT provide, host or
# distribute any app binary. App Store IPAs are DRM-encrypted and cannot be
# patched (LiveContainer and TrollFools both need a decrypted Mach-O).
#
# Usage: bash scripts/patch_ipa.sh <IPA_URL> <path/to/PerAppProxy.dylib>
# Output: build/Proxied.ipa
#
# Recommended alternative: inject on-device with TrollFools, or import the dylib
# through LiveContainer's Tweaks tab. Those paths handle signing/entitlements
# correctly; this script is best-effort for automation only.

set -euo pipefail

IPA_URL="${1:?usage: patch_ipa.sh <IPA_URL> <DYLIB>}"
DYLIB="${2:?usage: patch_ipa.sh <IPA_URL> <DYLIB>}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "==> downloading IPA"
curl -fL --retry 2 -o "$WORK/input.ipa" "$IPA_URL"

echo "==> extracting"
mkdir -p "$WORK/payload"
unzip -q "$WORK/input.ipa" -d "$WORK/payload"
APP="$(find "$WORK/payload/Payload" -maxdepth 1 -type d -name '*.app' | head -n 1)"
if [ -z "$APP" ]; then echo "Payload/*.app not found"; exit 1; fi

EXE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Info.plist")"
BINARY="$APP/$EXE"
echo "==> target binary: $EXE"

echo "==> preserving original entitlements"
ldid -e "$BINARY" > "$WORK/entitlements.xml" 2>/dev/null || true
if [ ! -s "$WORK/entitlements.xml" ]; then
  cat > "$WORK/entitlements.xml" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict/></plist>
PLIST
fi

echo "==> copying dylib"
mkdir -p "$APP/Frameworks"
cp "$DYLIB" "$APP/Frameworks/PerAppProxy.dylib"
ldid -S "$APP/Frameworks/PerAppProxy.dylib" 2>/dev/null || true

echo "==> building insert_dylib"
git clone --depth 1 https://github.com/tyilo/insert_dylib.git "$WORK/insert_dylib" >/dev/null 2>&1
xcodebuild -project "$WORK/insert_dylib/insert_dylib.xcodeproj" \
           -scheme insert_dylib -configuration Release \
           -derivedDataPath "$WORK/derived" \
           CODE_SIGNING_ALLOWED=NO >/dev/null
INSERT="$(find "$WORK/derived" -type f -name insert_dylib -perm -u+x | head -n 1)"
if [ -z "$INSERT" ]; then echo "insert_dylib build failed"; exit 1; fi

echo "==> injecting LC_LOAD_DYLIB"
"$INSERT" --all-yes --inplace \
  '@executable_path/Frameworks/PerAppProxy.dylib' "$BINARY"

echo "==> re-signing app binary"
ldid -S"$WORK/entitlements.xml" "$BINARY"

echo "==> repacking"
mkdir -p "$ROOT/build"
OUT="$ROOT/build/Proxied.ipa"
rm -f "$OUT"
(cd "$WORK/payload" && zip -qry "$OUT" Payload)
echo "==> $OUT"
echo "NOTE: verify entitlements / login before relying on this IPA. On-device"
echo "      injection with TrollFools or LiveContainer Tweaks is more reliable."
