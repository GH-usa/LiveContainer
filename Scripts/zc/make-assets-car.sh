#!/usr/bin/env bash
# Rebuilds Scripts/zc/Assets.car, the prebuilt asset catalog assemble.py
# ships for the app icon's dark and tinted variants (loose PNGs can't carry
# them). Run it after render-icon.sh changes the icon sets:
#
#   Scripts/zc/make-assets-car.sh
#
# It syncs the icon sets and launch wallpaper from Resources/Assets.xcassets into the IconCar
# project beside it, builds that project with xtool (whose actool compiles
# the catalog the way Xcode's does), and copies the built Assets.car here.
# Needs xtool on PATH (or XTOOL set to it).
set -euo pipefail
ZC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$ZC/../.." && pwd)"
CATALOG="$REPO/Resources/Assets.xcassets"
ICONCAR="$ZC/iconcar"
XTOOL="${XTOOL:-xtool}"
command -v "$XTOOL" >/dev/null || { echo "error: xtool is not on PATH (set XTOOL)" >&2; exit 1; }

for set in ZCAppIcon.appiconset AppIconGrey.appiconset DefaultWallpaperPhone.imageset DefaultWallpaperPad.imageset ZCLaunchBackground.colorset ZCLaunchIcon.imageset; do
    rm -rf "$ICONCAR/Sources/IconCar/Resources/Assets.xcassets/$set"
    cp -r "$CATALOG/$set" "$ICONCAR/Sources/IconCar/Resources/Assets.xcassets/"
done

cd "$ICONCAR"
rm -f .build/.lock
"$XTOOL" dev build
car="$(find .build -name Assets.car -print -quit)"
[[ -n "$car" ]] || { echo "error: the IconCar build produced no Assets.car" >&2; exit 1; }
cp "$car" "$ZC/Assets.car"
echo "Wrote $ZC/Assets.car"
storyboard="$(find .build -name 'LaunchScreen.storyboardc' -print -quit)"
[[ -n "$storyboard" ]] || { echo "error: the IconCar build produced no LaunchScreen.storyboardc" >&2; exit 1; }
rm -rf "$ZC/LaunchScreen.storyboardc"
cp -r "$storyboard" "$ZC/LaunchScreen.storyboardc"
echo "Wrote $ZC/LaunchScreen.storyboardc"
