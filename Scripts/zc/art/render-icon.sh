#!/usr/bin/env bash
# Renders zContainer's alternate icons from AppIcon.svg. Run it after changing
# the SVG, then commit the PNGs:
#
#   Scripts/zc/art/render-icon.sh
#
# Writes:
# - Resources/Assets.xcassets/AppIconGrey.appiconset and Resources/AppIconGrey*.png:
#   the grey icon LiveContainer gives a second copy of the app, in grey.
# - Resources/AppIcons/AppIcon<Name><size>.png: the icons Settings > Home Screen
#   offers instead, OG (AppIconOG.svg) and the grid on other colors.
# - Scripts/zc/art/icon-preview.png: the icon masked the way iOS shows it, for review.
#
# NOT written here: Resources/Assets.xcassets/ZCAppIcon.appiconset. Since
# 2.0.0.4 it holds zContainer's original upstream artwork byte-for-byte
# (baseline commit d0804ad, Resources/Assets.xcassets/AppIcon.appiconset:
# AppIcon1024.png and AppIconDark1024.png are the same pink-grid original,
# "AppIconDark1024 1.png" is the tinted variant). Do NOT regenerate it from
# AppIcon.svg — the re-rendered version shipped in 2.0.0.3 differed in detail
# from the original and was reverted. After touching ZCAppIcon.appiconset,
# rebuild Scripts/zc/Assets.car via the zc-assets GitHub Actions workflow
# (.github/workflows/zc-assets.yml); the Linux build resizes the set's
# any-appearance PNG into the loose AppIcon PNGs and ships the prebuilt car
# beside them.
#
# Needs rsvg-convert (librsvg) and ImageMagick.
set -euo pipefail
ART="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$ART/../../.." && pwd)"
SVG="$ART/AppIcon.svg"
ICONS="$REPO/Resources/Assets.xcassets/ZCAppIcon.appiconset"
GREY="$REPO/Resources/Assets.xcassets/AppIconGrey.appiconset"
MAGICK="$(command -v magick || command -v convert || echo "$HOME/workspace/toolchains/bin/magick")"
# SVG rasterizer: rsvg-convert when present, else cairosvg via python3.
svg2png() { # <size> <output>: SVG on stdin
    if command -v rsvg-convert >/dev/null; then
        rsvg-convert -w "$1" -h "$1" -o "$2"
    else
        python3 -c 'import cairosvg,sys; cairosvg.svg2png(bytestring=sys.stdin.buffer.read(), write_to=sys.argv[1], output_width=int(sys.argv[2]), output_height=int(sys.argv[2]))' "$2" "$1"
    fi
}

# The gradient's two stops, which the tinted and grey icons recolor; the tiles
# stay white.
LIGHT='#E64BAE'
DARK='#A3156F'
BACKGROUND='#161616'

# render <size> <output> [sed expression]: the SVG, recolored by the expression,
# as an opaque RGB PNG (an app icon has no alpha channel).
render() {
    local size=$1 out=$2 recolor=${3:-}
    local tmp
    tmp="$(mktemp)"
    sed -e "${recolor:-s/^//}" "$SVG" | svg2png "$size" "$tmp"
    python3 -c 'from PIL import Image; import sys; im=Image.open(sys.argv[1]).convert("RGBA"); bg=Image.new("RGBA", im.size, (22,22,22,255)); bg.alpha_composite(im); bg.convert("RGB").save(sys.argv[2])' "$tmp" "$out"
    rm -f "$tmp"
}

TINTED="s/$LIGHT/#000000/g; s/$DARK/#000000/g"
GREYED="s/$LIGHT/#8E8E93/g; s/$DARK/#5A5A5E/g"

# ZCAppIcon.appiconset is upstream original artwork (see header) — never
# render into it from the SVG. The lines that used to write it are gone on
# purpose; restoring them would reintroduce the 2.0.0.3 re-render.
render 1024 "$GREY/AppIconGrey1024.png" "$GREYED"
render 1024 "$GREY/AppIconGreyDark1024.png" "$GREYED"
render 1024 "$GREY/AppIconGreyTinted1024.png" "$TINTED"
render 120 "$REPO/Resources/AppIconGrey60x60@2x.png" "$GREYED"
render 152 "$REPO/Resources/AppIconGrey76x76@2x~ipad.png" "$GREYED"

# The icons Settings > Home Screen offers instead, at the sizes iOS asks for, in
# Resources/AppIcons, which the Linux build copies into the app and lists in
# Info.plist's CFBundleAlternateIcons by name. OG is zContainer's first icon
# (AppIconOG.svg); the rest are the grid on the colors Zeus offers too. Keep the
# names in step with AppIconChoice.
ALTERNATES="$REPO/Resources/AppIcons"
mkdir -p "$ALTERNATES"
rm -f "$ALTERNATES"/*.png

# alternate <name> <svg> [sed expression]: one icon at iPhone 2x and 3x and iPad
# and iPad Pro 2x.
alternate() {
    local name=$1 svg=$2 recolor=${3:-}
    for size in 60x60@2x:120 60x60@3x:180 76x76@2x:152 83.5x83.5@2x:167; do
        local tmp
        tmp="$(mktemp)"
        sed -e "${recolor:-s/^//}" "$svg" | svg2png "${size#*:}" "$tmp"
        python3 -c 'from PIL import Image; import sys; im=Image.open(sys.argv[1]).convert("RGBA"); bg=Image.new("RGBA", im.size, (22,22,22,255)); bg.alpha_composite(im); bg.convert("RGB").save(sys.argv[2])' "$tmp" "$ALTERNATES/AppIcon$name${size%:*}.png"
        rm -f "$tmp"
    done
}

alternate OG "$ART/AppIconOG.svg"
# The tiles are recolored first, so Light's white gradient doesn't turn pink too.
while read -r name light dark tiles; do
    alternate "$name" "$SVG" "s/#FFFFFF/$tiles/g; s/$LIGHT/$light/g; s/$DARK/$dark/g"
done <<'ICONS'
Purple #A855F7 #6D28D9 #FFFFFF
Blue   #60A5FA #1D4ED8 #FFFFFF
Teal   #2DD4BF #0F766E #FFFFFF
Green  #4ADE80 #15803D #FFFFFF
Orange #FDBA74 #EA580C #FFFFFF
Red    #F87171 #B91C1C #FFFFFF
Gold   #FCD34D #D97706 #FFFFFF
Mono   #48484A #0C0C0D #FFFFFF
Light  #FFFFFF #E9E9EE #DB2C99
ICONS

# The preview: the shipped icon (the upstream original in ZCAppIcon.appiconset)
# inside the shape iOS masks it to (continuous corners).
MASK='<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024"><path fill="#fff" d="M281.3 0 L742.7 0 C823.7 0 864.2 0 907.8 13.8 C955.4 31.1 992.9 68.6 1010.2 116.2 C1024 159.8 1024 200.3 1024 281.3 L1024 742.7 C1024 823.7 1024 864.2 1010.2 907.8 C992.9 955.4 955.4 992.9 907.8 1010.2 C864.2 1024 823.7 1024 742.7 1024 L281.3 1024 C200.3 1024 159.8 1024 116.2 1010.2 C68.6 992.9 31.1 955.4 13.8 907.8 C0 864.2 0 823.7 0 742.7 L0 281.3 C0 200.3 0 159.8 13.8 116.2 C31.1 68.6 68.6 31.1 116.2 13.8 C159.8 0 200.3 0 281.3 0 Z"/></svg>'
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
printf '%s' "$MASK" | svg2png 1024 "$tmp/mask.png"
python3 -c 'from PIL import Image; import sys; icon=Image.open(sys.argv[1]).convert("RGBA"); mask=Image.open(sys.argv[2]).convert("L"); icon.putalpha(mask); icon.save(sys.argv[3])' "$ICONS/AppIcon1024.png" "$tmp/mask.png" "$ART/icon-preview.png"
echo "Rendered the alternate icons from $SVG (ZCAppIcon.appiconset untouched: upstream original)"
