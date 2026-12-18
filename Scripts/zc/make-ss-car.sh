#!/usr/bin/env bash
# Rebuilds the SideStore framework's Assets.car from the vendored
# SideStore catalogs in iconcar-ss (SS's Assets/Icons/Colors
# catalogs merged, alternate iconsets slimmed to one 180x180
# rendition each so the pack adds well under 3MB). Run it after
# the vendored catalogs change:
#
#   Scripts/zc/make-ss-car.sh
#
# It builds the SSIconCar project with xtool (whose actool
# compiles the catalog the way Xcode's does), validates the car
# against the one it replaces (every rendition name the old car
# carried must still be there, plus the alternate icons), and
# only then installs it into the framework. Needs xtool on PATH
# (or XTOOL set to it) and python3.
set -euo pipefail
ZC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$ZC/../.." && pwd)"
ICONCAR="$ZC/iconcar-ss"
FRAMEWORK_CAR="$REPO/Resources/Frameworks/SideStoreApp.framework/Assets.car"
XTOOL="${XTOOL:-xtool}"
command -v "$XTOOL" >/dev/null || { echo "error: xtool is not on PATH (set XTOOL)" >&2; exit 1; }

cd "$ICONCAR"
rm -f .build/.lock
"$XTOOL" dev build
car="$(find .build -name Assets.car -print -quit)"
[[ -n "$car" ]] || { echo "error: the SSIconCar build produced no Assets.car" >&2; exit 1; }

python3 "$ZC/validate-ss-car.py" "$FRAMEWORK_CAR" "$car"
cp "$car" "$FRAMEWORK_CAR"
echo "Wrote $FRAMEWORK_CAR ($(stat -c%s "$FRAMEWORK_CAR") bytes)"
