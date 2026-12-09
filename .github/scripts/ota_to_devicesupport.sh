#!/bin/bash
# Turn the full OTA update of one Apple release build into a
# "<platform> DeviceSupport/<version> (<build>) <arch>" folder with the Symbols/ + Info.plist layout Xcode
# creates when it syncs a device, packed as <output dir>/<platform>_<version>_<build>.tar.gz.
#
# usage: .github/scripts/ota_to_devicesupport.sh <device> <build> <output dir>
#   e.g. .github/scripts/ota_to_devicesupport.sh AppleTV14,1 24K157 out
#
# For builds Apple ships only as OTA updates, such as tvOS on Apple TVs newer than AppleTV6,2. 27.x OTAs
# use LZRaven compression, which `ipsw ota extract` decodes only on macOS 27 or newer. Needs Xcode and
# blacktop's ipsw CLI. Work files go to $OTA_WORK_DIR (default ./ota-work): about 5 GB of OTA, 5 GB of
# dyld cache and 4 GB of symbols.
set -euo pipefail

[ $# -eq 3 ] || { sed -n '2,12p' "$0"; exit 2; }
DEVICE="$1"; BUILD="$2"; OUT="$3"
[[ "$DEVICE" =~ ^[A-Za-z]+[0-9]+,[0-9]+$ ]] || { echo "Not a device identifier: $DEVICE" >&2; exit 2; }
[[ "$BUILD" =~ ^[0-9]+[A-Z][0-9]+[a-z]?$ ]] || { echo "Not a build: $BUILD" >&2; exit 2; }
case "$DEVICE" in
  iPhone*|iPad*|iPod*) PLATFORM=iOS; SDK_PLATFORM=iPhoneOS ;;
  Watch*) PLATFORM=watchOS; SDK_PLATFORM=WatchOS ;;
  AppleTV*) PLATFORM=tvOS; SDK_PLATFORM=AppleTVOS ;;
  *) echo "Unsupported device type $DEVICE" >&2; exit 2 ;;
esac

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="${OTA_WORK_DIR:-$PWD/ota-work}"
mkdir -p "$WORK/keys" "$WORK/bin" "$OUT"
XCODE_VERSION="$(xcodebuild -version | awk 'NR==1 {print $2}')"

# The OTA's metadata lists every full and delta update to this build with its AEA key, plus recoveryOS
# updates. The full update is the largest SoftwareUpdate asset.
ipsw download ota --platform "$(echo "$PLATFORM" | tr '[:upper:]' '[:lower:]')" --device "$DEVICE" \
  --build "$BUILD" --fcs-keys --confirm --output "$WORK/keys" < /dev/null
read -r URL KEY VERSION < <(python3 -I - "$WORK/keys/ota_fcs_keys.json" "$DEVICE" "$BUILD" <<'EOF'
import json, sys
path, device, build = sys.argv[1:]
entries = [e for e in json.load(open(path))
           if e.get("build") == build and device in e.get("devices", [])
           and "/com_apple_MobileAsset_SoftwareUpdate/" in e.get("url", "")]
if not entries:
    sys.exit("No OTA for %s %s" % (device, build))
full = max(entries, key=lambda e: e["size"])
if not full["url"].startswith("https://updates.cdn-apple.com/"):
    sys.exit("Unexpected OTA host: %s" % full["url"])
print(full["url"], full["key"], full["version"])
EOF
)
echo "== $PLATFORM $VERSION ($BUILD) from $URL"
OTA="$WORK/${DEVICE}_${BUILD}.aea"
curl -fL --retry 5 -C - -o "$OTA" "$URL"

ipsw ota extract "$OTA" --dyld --confirm --key-val "$KEY" --output "$WORK/dyld" < /dev/null
rm -f "$OTA"

# The main cache file; its subcaches have a .NN suffix. A CPU-variant cache such as
# dyld_shared_cache_arm64e_x1 is named after its base arch.
CACHE=""
for ARCH in arm64e arm64_32 arm64; do
  CACHE="$(find "$WORK/dyld" -type f \( -name "dyld_shared_cache_$ARCH" -o -name "dyld_shared_cache_${ARCH}_x*" \) ! -name '*.*' | head -1)"
  [ -n "$CACHE" ] && break
done
[ -n "$CACHE" ] || { echo "No dyld_shared_cache in the OTA" >&2; exit 1; }

BUNDLE="$(xcode-select -p)/Platforms/$SDK_PLATFORM.platform/usr/lib/dsc_extractor.bundle"
[ -e "$BUNDLE" ] || { echo "dsc_extractor.bundle not found at $BUNDLE; install the $PLATFORM platform in Xcode" >&2; exit 1; }
DSC_VERSION="$(what "$BUNDLE" | sed -n 's/.*PROJECT:dyld-\([0-9]*\).*/\1/p' | head -1).0.0.0.0"
clang -fblocks -O2 -o "$WORK/bin/dsc_extract" "$HERE/dsc_extract.c"

NAME="$VERSION ($BUILD) $ARCH"
DEST="$WORK/DeviceSupport/$NAME"
rm -rf "$DEST"; mkdir -p "$DEST/Symbols"
echo "Extracting $CACHE"
"$WORK/bin/dsc_extract" "$BUNDLE" "$CACHE" "$DEST/Symbols"
[ -d "$DEST/Symbols/System/Library" ] || { echo "Extraction produced no System/Library" >&2; exit 1; }
rm -rf "$WORK/dyld"
/usr/libexec/PlistBuddy -c "Add :DateCollected date $(date)" \
  -c "Add ':DSC Extractor Version' string $DSC_VERSION" \
  -c "Add :Version string $XCODE_VERSION" "$DEST/Info.plist" >/dev/null
echo "Built $NAME ($(find "$DEST/Symbols" -type f | wc -l | tr -d ' ') files)"

TARBALL="$OUT/${PLATFORM}_${VERSION}_${BUILD}.tar.gz"
tar -C "$WORK/DeviceSupport" -czf "$TARBALL" "$NAME"
rm -rf "$DEST"
echo "Wrote $TARBALL ($(du -h "$TARBALL" | cut -f1))"
