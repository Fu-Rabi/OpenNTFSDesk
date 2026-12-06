#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=13.3
if [[ "${1:-}" != --swift-only ]]; then
    bash Engine/build.sh
fi
contents="Open NTFS Desk.app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources/Tools" "$contents/Resources/Licenses" build/swiftcache
cp Info.plist "$contents/"
cp LICENSE "$contents/Resources/Licenses/MIT.txt"
cp THIRD-PARTY.md "$contents/Resources/Licenses/"
cp Engine/LICENSE-*.txt "$contents/Resources/Licenses/"
# macOS selects the matching point size and backing scale in Finder and the Dock.
iconset="build/AppIcon.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
    for scale in 1 2; do
        suffix=""
        if [[ "$scale" == 2 ]]; then suffix="@2x"; fi
        pixels=$((size * scale))
        sips -z "$pixels" "$pixels" Assets/AppIcon.png --out "$iconset/icon_${size}x${size}${suffix}.png" >/dev/null
    done
done
iconutil -c icns "$iconset" -o "$contents/Resources/AppIcon.icns"
for tool in mkntfs ntfsfix ntfscat; do
    cp "Engine/build/ntfsprogs/$tool" "$contents/Resources/Tools/"
done
swiftc -O -target "$(uname -m)-apple-macosx$MACOSX_DEPLOYMENT_TARGET" -file-prefix-map "$PWD=." -module-cache-path build/swiftcache -import-objc-header Engine/DeskEngine.h \
    Sources/*.swift Finder/FinderShare.swift Engine/build/libdesk.a Engine/build/libntfs-3g.a \
    -framework CoreFoundation -framework DiskArbitration -framework IOKit \
    -o "$contents/MacOS/OpenNTFSDesk"
codesign --force --sign - "Open NTFS Desk.app"
echo "Built Open NTFS Desk.app"
