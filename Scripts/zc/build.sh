#!/usr/bin/env bash
# Builds a zContainer IPA on Linux, without Xcode, from this checkout.
#
#   Scripts/zc/build.sh
#       The app with all its extensions: build/zc/zContainer.ipa
#   ZC_BUNDLE_ID=com.example.app ZC_EXTENSIONS=0 ZC_DISPLAY_NAME="My Name" \
#   ZC_IPA_NAME=Custom.ipa Scripts/zc/build.sh
#       Another bundle ID (extension IDs follow it), no extensions, another name.
#
# See env.sh for every setting and what the build needs installed.
#
# It mirrors the Release configuration of LiveContainer.xcodeproj. Sources are
# collected by folder, so files added upstream are picked up; the target folders
# are listed below. Before building, pbxproj.py compares the Xcode project with
# pbxproj-snapshot.txt and stops if it changed, because a setting this script
# doesn't copy would only show up as a crash on the device.
#
# Output: $ZC_BUILD_DIR/<name>.ipa, with the staged app, objects and logs in
# $ZC_BUILD_DIR/<name>/. Like the official IPA it is ad-hoc signed, with each
# target's entitlements, so a sideloader can see what to register; it still has
# to be signed when installing it (Zeus, xtool install or another sideloader).
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
cd "$ZC_REPO"
started=$SECONDS
GIT_BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)"
GIT_COMMIT="$(git log -1 --format=%h 2>/dev/null || echo unknown)"

if ! "$PYTHON" "$ZC_SCRIPTS/pbxproj.py" check "$ZC_REPO"; then
    [[ "${ZC_ALLOW_PBXPROJ_DRIFT:-0}" == 1 ]] || exit 1
    echo "warning: building anyway because ZC_ALLOW_PBXPROJ_DRIFT=1" >&2
fi
# LaunchAppExtension's App Intents metadata (gen/LaunchAppExtension) is written by
# hand, since only Xcode can extract it. Stop when the intent's source changed.
INTENT_SOURCES="$ZC_SCRIPTS/gen/LaunchAppExtension/sources.sha256"
if [[ "$ZC_EXTENSIONS" == 1 ]] && ! sha256sum LaunchAppExtension/*.swift | diff -u "$INTENT_SOURCES" - >&2; then
    echo "error: LaunchAppExtension's Swift sources changed since gen/LaunchAppExtension/Metadata.appintents was" \
        "written. Update it to match (or copy it from an Xcode build of this commit), then run" \
        "sha256sum LaunchAppExtension/*.swift > Scripts/zc/gen/LaunchAppExtension/sources.sha256" >&2
    [[ "${ZC_ALLOW_INTENT_DRIFT:-0}" == 1 ]] || exit 1
    echo "warning: building anyway because ZC_ALLOW_INTENT_DRIFT=1" >&2
fi

NAME="${ZC_IPA_NAME%.ipa}"
WORK="$ZC_BUILD_DIR/$NAME"
APP="$WORK/Payload/LiveContainer.app"
CACHE="$ZC_BUILD_DIR/cache"
rm -rf "$WORK" "$ZC_BUILD_DIR/$ZC_IPA_NAME"
mkdir -p "$WORK"/{obj,gen,include,modules,logs,failed} "$APP/Frameworks" "$CACHE"

echo "Building $ZC_IPA_NAME: $ZC_BUNDLE_ID, extensions=$ZC_EXTENSIONS, iOS $ZC_MIN_IOS," \
    "SDK $ZC_SDK_VERSION (recorded as $ZC_RECORDED_SDK), ad-hoc signing=$ZC_ADHOC_SIGN, $ZC_JOBS jobs"

# ZCJIT module sources live in Jonny-Zhou/LCTweaks (ZCJIT/), pinned by
# Scripts/zc/zcjit-pin.txt (commit + per-file SHA-256). The fetch is
# cached under $CACHE, so later builds run offline from the cache;
# ZC_ZCJIT_SRC overrides with a local folder. A failed fetch with no
# valid cache stops the build rather than compiling anything else.
ZCJIT_PIN_COMMIT="$(awk '$1 == "commit" { print $2 }' "$ZC_SCRIPTS/zcjit-pin.txt")"
zcjit_verify() {
    local dir="$1" name hash
    while read -r name hash; do
        [[ "$name" == "commit" || "$name" == \#* || -z "$name" ]] && continue
        [[ -f "$dir/$name" ]] || return 1
        [[ "$(sha256sum "$dir/$name" | awk '{ print $1 }')" == "$hash" ]] || return 1
    done < "$ZC_SCRIPTS/zcjit-pin.txt"
    return 0
}
if [[ -n "${ZC_ZCJIT_SRC:-}" ]]; then
    ZCJIT_SRC="$ZC_ZCJIT_SRC"
    echo "ZCJIT sources: $ZCJIT_SRC (ZC_ZCJIT_SRC override)"
else
    ZCJIT_SRC="$CACHE/zcjit-$ZCJIT_PIN_COMMIT"
    if zcjit_verify "$ZCJIT_SRC"; then
        echo "ZCJIT sources: cache $ZCJIT_SRC (LCTweaks ${ZCJIT_PIN_COMMIT:0:7})"
    else
        echo "ZCJIT sources: fetching LCTweaks ${ZCJIT_PIN_COMMIT:0:7}"
        mkdir -p "$ZCJIT_SRC"
        if ! ZCJIT_SRC="$ZCJIT_SRC" ZCJIT_PIN_COMMIT="$ZCJIT_PIN_COMMIT" "$PYTHON" - <<'PYEOF'
import os, sys, urllib.request
base = f"https://raw.githubusercontent.com/Jonny-Zhou/LCTweaks/{os.environ['ZCJIT_PIN_COMMIT']}/ZCJIT/"
for name in ["ZCJIT.swift", "ZCJIT-Bridging-Header.h", "ZCJIT.framework.module.json"]:
    try:
        data = urllib.request.urlopen(base + name, timeout=60).read()
    except Exception as e:
        print(f"fetch failed: {name}: {e}", file=sys.stderr)
        sys.exit(1)
    open(os.path.join(os.environ["ZCJIT_SRC"], name), "wb").write(data)
PYEOF
        then
            echo "error: could not fetch ZCJIT sources and no valid cache exists." >&2
            echo "Connect once, or set ZC_ZCJIT_SRC to a folder holding the three ZCJIT files." >&2
            exit 1
        fi
        zcjit_verify "$ZCJIT_SRC" || { echo "error: fetched ZCJIT sources do not match zcjit-pin.txt" >&2; exit 1; }
    fi
fi
export ZC_ZCJIT_SRC="$ZCJIT_SRC"

# Which folders each product is built from. A folder holding a kind of file its
# product doesn't compile stops the build instead of leaving the file out.
declare -A FOLDERS=(
    [LiveContainerShared]="LiveContainer"
    [LiveContainerSwiftUI]="LiveContainerSwiftUI MultitaskSupport"
    [TweakLoader]="TweakLoader"
    [TestJITLess]="TestJITLess"
    [ZSign]="ZSign"
    [LiveProcess]="LiveProcess"
    [ShareExtension]="ShareExtension"
    [LaunchAppExtension]="LaunchAppExtension"
    [SideStoreSupport]="SideStoreSupport"
    [ZCJIT]="$ZCJIT_SRC"
)
declare -A KINDS=(
    [LiveContainerShared]="m c" [LiveContainerSwiftUI]="swift m" [TweakLoader]="m" [TestJITLess]="m"
    [ZSign]="cpp mm" [LiveProcess]="m" [ShareExtension]="swift m"
    [LaunchAppExtension]="swift m"
    [SideStoreSupport]="swift m"
    [ZCJIT]="swift"
)
PRODUCTS=(LiveContainerShared LiveContainerSwiftUI TweakLoader TestJITLess ZSign ZCJIT)
if [[ "$ZC_EXTENSIONS" == 1 ]]; then
    PRODUCTS+=(LiveProcess ShareExtension LaunchAppExtension)
fi
if [[ "$ZC_SIDESTORE" == 1 ]]; then
    PRODUCTS+=(SideStoreSupport)
fi

# sources <product> <extension>: that product's files of one kind, sorted.
sources() {
    local dirs
    read -ra dirs <<< "${FOLDERS[$1]}"
    find "${dirs[@]}" -type f -name "*.$2" ! -path LiveContainer/main.c | LC_ALL=C sort
}

for product in "${!FOLDERS[@]}"; do
    read -ra dirs <<< "${FOLDERS[$product]}"
    while IFS= read -r file; do
        ext="${file##*.}"
        [[ " ${KINDS[$product]} " == *" $ext "* ]] ||
            zc_die "$file: $product is not set up to compile .$ext files (Scripts/zc/build.sh)"
    done < <(find "${dirs[@]}" -type f \( -name '*.swift' -o -name '*.m' -o -name '*.mm' -o -name '*.c' \
        -o -name '*.cpp' -o -name '*.cc' -o -name '*.s' -o -name '*.S' \) ! -path LiveContainer/main.c)
    unsupported="$(find "${dirs[@]}" \( -name '*.storyboard' -o -name '*.xib' -o -name '*.xcassets' -o -name '*.xcstrings' \
        -o -name '*.xcdatamodeld' -o -name '*.metal' -o -name '*.intentdefinition' \))"
    [[ -z "$unsupported" ]] || zc_die "the Linux build can't compile these resources yet: $unsupported"
done

# Xcode's header maps let any project header be included by name; list every
# folder that holds headers instead. gen/ gets the generated *-Swift.h headers and
# include/openssl points at OpenSSL's headers (Linux paths are case-sensitive).
INCLUDES=(-I "$WORK/gen" -I "$WORK/include")
while IFS= read -r dir; do
    case "$dir" in
        /*) INCLUDES+=(-I "$dir") ;;
        *) INCLUDES+=(-I "$ZC_REPO/$dir") ;;
    esac
done < <(find LiveContainer LiveContainerSwiftUI MultitaskSupport TweakLoader TestJITLess ZSign \
    LiveProcess ShareExtension LaunchAppExtension SideStoreSupport "$ZCJIT_SRC" litehook/src litehook/external -name '*.h' -printf '%h\n' | LC_ALL=C sort -u)
ln -sfn "$ZC_OPENSSL/OpenSSL.framework/Headers" "$WORK/include/openssl"
XCC=()
for flag in "${INCLUDES[@]}"; do XCC+=(-Xcc "$flag"); done

# Compiler flags (Release: -Os, NS_BLOCK_ASSERTIONS). compile() adds ARC and weak
# references for Objective-C files.
CFLAGS=(-target "arm64-apple-ios$ZC_MIN_IOS" -isysroot "$ZC_SDK" -Os -g0 -std=gnu17
    -fmodules "-fmodules-cache-path=$CACHE/clang-modules" -DNS_BLOCK_ASSERTIONS=1 "${INCLUDES[@]}")
SHARED_CFLAGS=("${CFLAGS[@]}" -fcommon)                  # OTHER_CFLAGS of LiveContainerShared
VERSION_DEFINES=(-DCONFIG_TYPE='"Release"' -DCONFIG_BRANCH="\"$GIT_BRANCH\"" -DCONFIG_COMMIT="\"$GIT_COMMIT\"")
UI_CFLAGS=("${CFLAGS[@]}" "${VERSION_DEFINES[@]}")       # OTHER_CFLAGS of LiveContainerSwiftUI
EXT_CFLAGS=("${CFLAGS[@]}" -fapplication-extension)
# ZSign's C++ and Objective-C++ build without modules: with them, clang hides
# Foundation's methods from gnu++20 Objective-C++. compile() adds ARC for .mm.
CXXFLAGS=(-target "arm64-apple-ios$ZC_MIN_IOS" -isysroot "$ZC_SDK" -Os -g0 -std=gnu++20 -stdlib=libc++
    -DNS_BLOCK_ASSERTIONS=1 -F "$ZC_OPENSSL" "${INCLUDES[@]}")

SWIFTFLAGS=(-target "arm64-apple-ios$ZC_MIN_IOS" -sdk "$ZC_SDK" -resource-dir "$ZC_SWIFT_RESOURCES"
    -module-cache-path "$CACHE/swift-modules" -swift-version 5 -O -wmo
    -parse-as-library  # LCBootstrap looks up the SwiftUI app's `main` by name
    -Xfrontend -enable-cross-import-overlays
    -load-plugin-executable "$ZC_MACROS#SwiftUIMacros"
    -load-plugin-library "$ZC_SWIFT_PLUGINS/libObservationMacros.so"
    -load-plugin-executable "$ZC_MACROS#AppIntentsMacros"
    "${XCC[@]}")
# SWIFT_APPROACHABLE_CONCURRENCY and SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY,
# set on ShareExtension and LaunchAppExtension.
APPROACHABLE=(-enable-upcoming-feature DisableOutwardActorInference
    -enable-upcoming-feature GlobalActorIsolatedTypesUsability -enable-upcoming-feature InferIsolatedConformances
    -enable-upcoming-feature InferSendableFromCaptures -enable-upcoming-feature NonisolatedNonsendingByDefault
    -enable-upcoming-feature MemberImportVisibility)

# Every link records ZC_RECORDED_SDK (env.sh), the SDK of the official build.
# Without it, binaries linked through swiftc claim the deployment target as their
# SDK and lose the iOS 26+ design; with the real SDK (27.x) iOS would apply its
# newer "linked on or after" rules to zContainer and the guest apps it runs.
PLATFORM=(-Xlinker -platform_version -Xlinker ios -Xlinker "$ZC_MIN_IOS" -Xlinker "$ZC_RECORDED_SDK")
BASE_LINKFLAGS=(-target "arm64-apple-ios$ZC_MIN_IOS" -isysroot "$ZC_SDK" "--ld-path=$ZC_LD" -mlinker-version=1200
    "${PLATFORM[@]}")
LINKFLAGS=("${BASE_LINKFLAGS[@]}" -fobjc-arc -fobjc-link-runtime)
CLINK=("$CLANG" "${LINKFLAGS[@]}")
CXXLINK=("$CLANGXX" "${LINKFLAGS[@]}" -stdlib=libc++)
SLINK=("$SWIFTC" -target "arm64-apple-ios$ZC_MIN_IOS" -sdk "$ZC_SDK" -resource-dir "$ZC_SWIFT_RESOURCES"
    "-ld-path=$ZC_LD" -Xclang-linker -mlinker-version=1200 "${PLATFORM[@]}" -Xlinker "$ZC_CLANG_RT")
FRAMEWORK_RPATHS=(-Xlinker -rpath -Xlinker @executable_path/Frameworks -Xlinker -rpath -Xlinker @loader_path/Frameworks)
EXTENSION_RPATHS=(-Xlinker -rpath -Xlinker @executable_path/Frameworks -Xlinker -rpath -Xlinker @executable_path/../../Frameworks)
DYLIB_VERSIONS=(-Xlinker -compatibility_version -Xlinker 1 -Xlinker -current_version -Xlinker 1)

# Parallel jobs. Each job's output goes to logs/<name>.log; a failing job prints
# its log and leaves a marker, and `finish` stops the build if any job failed.
job() {
    local name=$1; shift
    while (( $(jobs -rp | wc -l) >= ZC_JOBS )); do wait -n || true; done
    (
        if ! "$@" > "$WORK/logs/$name.log" 2>&1; then
            { echo "error: $name failed:"; echo "  $*" | cut -c1-600
              grep -v 'does not support linking for platform' "$WORK/logs/$name.log" | tail -n 40; } >&2
            touch "$WORK/failed/$name"
        fi
    ) &
}
finish() {
    wait
    local failed
    failed="$(ls "$WORK/failed")"
    [[ -z "$failed" ]] || zc_die "$(wc -l <<< "$failed") step(s) failed: $(tr '\n' ' ' <<< "$failed")(logs in $WORK/logs)"
    echo "  $1 ($((SECONDS - started))s)"
}

# compile <product> <flags array name> <files...>: one object per file.
compile() {
    local product=$1 src obj
    local -n flags=$2
    shift 2
    mkdir -p "$WORK/obj/$product"
    for src in "$@"; do
        obj="$WORK/obj/$product/${src//\//_}.o"
        case "$src" in
            *.cpp) job "$product-${src//\//_}" "$CLANGXX" "${flags[@]}" -c "$src" -o "$obj" ;;
            *.mm)  job "$product-${src//\//_}" "$CLANGXX" "${flags[@]}" -fobjc-arc -fobjc-weak -c "$src" -o "$obj" ;;
            *.m)   job "$product-${src//\//_}" "$CLANG" "${flags[@]}" -fobjc-arc -fobjc-weak -c "$src" -o "$obj" ;;
            *)     job "$product-${src//\//_}" "$CLANG" "${flags[@]}" -c "$src" -o "$obj" ;;
        esac
    done
}

# swift_module <product> <bridging header> <extra swiftc flags...> -- <files...>
# One whole-module job; its code generation runs on ZC_JOBS threads, one object
# per source file, as Xcode does for whole-module builds.
swift_module() {
    local product=$1 header=$2 extra=()
    shift 2
    while [[ $1 != -- ]]; do extra+=("$1"); shift; done
    shift
    mkdir -p "$WORK/obj/$product"
    "$PYTHON" - "$WORK/obj/$product" "$ZC_REPO" "$@" > "$WORK/obj/$product.swift-outputs.json" <<'PY'
import json, os, sys
out, repo, files = sys.argv[1], sys.argv[2], sys.argv[3:]
name = lambda f: os.path.relpath(os.path.abspath(f), repo).replace('/', '_')
json.dump({f: {'object': os.path.join(out, name(f) + '.o')} for f in files}, sys.stdout, indent=1)
PY
    # The module itself isn't needed, but emitting the ObjC header writes one, so
    # give it a path inside the build folder (otherwise it lands in the repo root).
    job "$product-swift" "$SWIFTC" "${SWIFTFLAGS[@]}" "${extra[@]}" -module-name "$product" \
        -import-objc-header "$header" -emit-objc-header-path "$WORK/gen/$product-Swift.h" \
        -emit-module-path "$WORK/modules/$product.swiftmodule" \
        -num-threads "$ZC_JOBS" -output-file-map "$WORK/obj/$product.swift-outputs.json" -c "$@"
}

# objects <array name> <product>: that product's object files.
objects() { local -n list=$1; list=("$WORK/obj/$2"/*.o); }
has() { [[ " ${PRODUCTS[*]} " == *" $1 "* ]]; }

# 1. Everything that doesn't need a generated Swift header, with the Swift modules.
mapfile -t ui_swift < <(sources LiveContainerSwiftUI swift)
swift_module LiveContainerSwiftUI LiveContainerSwiftUI/LiveContainerSwiftUI-Bridging-Header.h -- "${ui_swift[@]}"
mapfile -t files < <(sources LiveContainerShared m; sources LiveContainerShared c)
compile LiveContainerShared SHARED_CFLAGS "${files[@]}" litehook/src/litehook.c
compile LiveContainer CFLAGS LiveContainer/main.c
mapfile -t files < <(sources TweakLoader m); compile TweakLoader CFLAGS "${files[@]}"
mapfile -t files < <(sources TestJITLess m); compile TestJITLess CFLAGS "${files[@]}"
mapfile -t files < <(sources ZSign cpp; sources ZSign mm); compile ZSign CXXFLAGS "${files[@]}"
if has LiveProcess; then
    mapfile -t files < <(sources LiveProcess m); compile LiveProcess EXT_CFLAGS "${files[@]}"
fi
for ext in ShareExtension LaunchAppExtension; do
    has $ext || continue
    mapfile -t files < <(sources $ext swift)
    swift_module $ext "$ext/$ext-Bridging-Header.h" -application-extension "${APPROACHABLE[@]}" -- "${files[@]}"
    mapfile -t files < <(sources $ext m); compile $ext EXT_CFLAGS "${files[@]}"
done
if has SideStoreSupport; then
    mapfile -t files < <(sources SideStoreSupport swift)
    swift_module SideStoreSupport SideStoreSupport/SideStore-Bridging-Header.h "${APPROACHABLE[@]}" -- "${files[@]}"
fi
# ZCJIT, the built-in JIT module payload: StikJIT 2.0.1 needs
# iOS 17.4, so it compiles and links at that deployment target
# while everything else stays at ZC_MIN_IOS.
ZCJIT_SWIFTFLAGS=()
for flag in "${SWIFTFLAGS[@]}"; do
    [[ "$flag" == "arm64-apple-ios$ZC_MIN_IOS" ]] && flag="arm64-apple-ios17.4"
    ZCJIT_SWIFTFLAGS+=("$flag")
done
mkdir -p "$WORK/obj/ZCJIT"
job ZCJIT-swift "$SWIFTC" "${ZCJIT_SWIFTFLAGS[@]}" -module-name ZCJIT \
    -import-objc-header "$ZCJIT_SRC/ZCJIT-Bridging-Header.h" \
    -emit-objc-header-path "$WORK/gen/ZCJIT-Swift.h" \
    -emit-module-path "$WORK/modules/ZCJIT.swiftmodule" \
    -F "$ZC_REPO/Dependencies/StikJIT.xcframework/ios-arm64" \
    -c "$ZCJIT_SRC/ZCJIT.swift" -o "$WORK/obj/ZCJIT/ZCJIT_ZCJIT.swift.o"
finish "compiled"

# The Swift module job can outlive finish's wait on slow machines (the
# ObjC header lands only at the end of whole-module codegen); phase 2
# imports it, so wait for the header itself before continuing.
for _ in $(seq 1 600); do
    [[ -s "$WORK/gen/LiveContainerSwiftUI-Swift.h" ]] && break
    sleep 1
done
[[ -s "$WORK/gen/LiveContainerSwiftUI-Swift.h" ]] || zc_die "LiveContainerSwiftUI-Swift.h was not generated"

# 2. LiveContainerSwiftUI's Objective-C, which imports LiveContainerSwiftUI-Swift.h.
mapfile -t files < <(sources LiveContainerSwiftUI m); compile LiveContainerSwiftUI UI_CFLAGS "${files[@]}"
if has SideStoreSupport; then
    mapfile -t files < <(sources SideStoreSupport m); compile SideStoreSupport UI_CFLAGS "${files[@]}"
fi
finish "compiled LiveContainerSwiftUI's Objective-C"

# 3. Link. LiveContainerShared first, since the others link against it.
# Only link what the code uses, as Xcode's build does: UIKit must not load before
# LCBootstrap has set up the guest app (SDK spoofing, then the guest's own
# libraries), and LiveProcess keeps it from loading at all (LiveProcess/main.m).
# check.py fails the build if any of these binaries links UIKit.
F="$APP/Frameworks"
mkdir -p "$F/LiveContainerShared.framework" "$F/LiveContainerSwiftUI.framework"
objects o LiveContainerShared
job link-LiveContainerShared "${CLINK[@]}" -dynamiclib "${DYLIB_VERSIONS[@]}" "${FRAMEWORK_RPATHS[@]}" \
    -install_name @rpath/LiveContainerShared.framework/LiveContainerShared \
    -framework Foundation -framework Security "${o[@]}" "$ZC_CLANG_RT" \
    -o "$F/LiveContainerShared.framework/LiveContainerShared"
finish "linked LiveContainerShared"

# OTHER_LDFLAGS of the LiveContainer target: its entry point is in main.c, which
# loads LiveContainerShared and calls LiveContainerMain. It is plain C, linked
# without the Objective-C flags so it loads nothing but libSystem, and it exports
# only the header, like an executable stripped by Xcode.
objects o LiveContainer
job link-LiveContainer "$CLANG" "${BASE_LINKFLAGS[@]}" -Xlinker -e -Xlinker _LiveContainerMainC \
    -Xlinker -exported_symbol -Xlinker __mh_execute_header \
    -Xlinker -rpath -Xlinker @executable_path/Frameworks "${o[@]}" "$ZC_CLANG_RT" -o "$APP/LiveContainer"
objects o LiveContainerSwiftUI
job link-LiveContainerSwiftUI "${SLINK[@]}" -emit-library -module-name LiveContainerSwiftUI "${DYLIB_VERSIONS[@]}" \
    "${FRAMEWORK_RPATHS[@]}" -Xlinker -install_name -Xlinker @rpath/LiveContainerSwiftUI.framework/LiveContainerSwiftUI \
    -Xlinker -U -Xlinker '_OBJC_CLASS_$_RBSTarget' -F "$F" -framework LiveContainerShared -framework IOKit -larchive \
    "${o[@]}" -o "$F/LiveContainerSwiftUI.framework/LiveContainerSwiftUI"
objects o TweakLoader
job link-TweakLoader "${CLINK[@]}" -dynamiclib "${DYLIB_VERSIONS[@]}" -install_name @rpath/TweakLoader.dylib \
    -Xlinker -U -Xlinker '_OBJC_CLASS_$_FBSSceneParameters' -Xlinker -U -Xlinker '_OBJC_CLASS_$_LSApplicationWorkspace' \
    -Xlinker -U -Xlinker '_OBJC_CLASS_$_DOCConfiguration' -framework Foundation -framework UIKit \
    "${o[@]}" "$ZC_CLANG_RT" -o "$F/TweakLoader.dylib"
objects o TestJITLess
job link-TestJITLess "${CLINK[@]}" -dynamiclib "${DYLIB_VERSIONS[@]}" -install_name @rpath/TestJITLess.dylib \
    -framework Foundation "${o[@]}" "$ZC_CLANG_RT" -o "$F/TestJITLess.dylib"
objects o ZSign
job link-ZSign "${CXXLINK[@]}" -dynamiclib "${DYLIB_VERSIONS[@]}" \
    -install_name @rpath/ZSign.dylib -F "$ZC_OPENSSL" -framework OpenSSL -framework Foundation \
    "${o[@]}" "$ZC_CLANG_RT" -o "$F/ZSign.dylib"
if has SideStoreSupport; then
    mkdir -p "$F/SideStoreSupport.framework"
    objects o SideStoreSupport
    job link-SideStoreSupport "${SLINK[@]}" -emit-library -module-name SideStoreSupport "${DYLIB_VERSIONS[@]}" \
        "${FRAMEWORK_RPATHS[@]}" -Xlinker -install_name -Xlinker @rpath/SideStoreSupport.framework/SideStoreSupport \
        -F "$F" -framework LiveContainerShared -framework Foundation -framework UIKit \
        -framework UserNotifications -framework CoreData \
        "${o[@]}" -o "$F/SideStoreSupport.framework/SideStoreSupport"
fi
if has LiveProcess; then
    # DEAD_CODE_STRIPPING = NO in the Xcode project; nothing here is dead-stripped.
    mkdir -p "$APP/PlugIns/LiveProcess.appex"
    objects o LiveProcess
    job link-LiveProcess "${CLINK[@]}" -fapplication-extension -Xlinker -e -Xlinker _NSExtensionMain \
        "${EXTENSION_RPATHS[@]}" -F "$F" -framework LiveContainerShared -framework Foundation \
        "${o[@]}" "$ZC_CLANG_RT" -o "$APP/PlugIns/LiveProcess.appex/LiveProcess"
fi
# ZCJIT links at iOS 17.4 (StikJIT's floor) and rides in
# Frameworks/ as the module seed (2.0.0.21: install signing
# gives it the host team there, which the LiveProcess
# payload load requires; the bundle root copy stayed
# build-team signed and the appex refused it). assemble.py
# embeds StikJIT.framework inside it. Its rpath finds that
# copy next to the payload binary wherever the module is
# seeded.
mkdir -p "$APP/Frameworks/ZCJIT.framework"
objects o ZCJIT
job link-ZCJIT "$SWIFTC" -target arm64-apple-ios17.4 -sdk "$ZC_SDK" \
    -resource-dir "$ZC_SWIFT_RESOURCES" "-ld-path=$ZC_LD" -Xclang-linker -mlinker-version=1200 \
    -Xlinker -platform_version -Xlinker ios -Xlinker 17.4 -Xlinker "$ZC_RECORDED_SDK" \
    -Xlinker "$ZC_CLANG_RT" -emit-library -module-name ZCJIT "${DYLIB_VERSIONS[@]}" \
    -Xlinker -rpath -Xlinker @loader_path/Frameworks \
    -Xlinker -rpath -Xlinker @executable_path/Frameworks \
    -Xlinker -install_name -Xlinker @rpath/ZCJIT.framework/ZCJIT \
    -F "$ZC_REPO/Dependencies/StikJIT.xcframework/ios-arm64" -framework StikJIT \
    "${o[@]}" -o "$APP/Frameworks/ZCJIT.framework/ZCJIT"
if has ShareExtension; then
    mkdir -p "$APP/PlugIns/ShareExtension.appex"
    objects o ShareExtension
    job link-ShareExtension "${SLINK[@]}" -emit-executable -application-extension \
        -Xlinker -e -Xlinker _NSExtensionMain "${EXTENSION_RPATHS[@]}" -F "$F" -framework LiveContainerShared \
        "${o[@]}" -o "$APP/PlugIns/ShareExtension.appex/ShareExtension"
fi
if has LaunchAppExtension; then
    # An ExtensionKit extension, but the Xcode project embeds it in PlugIns with
    # the others. Like every extension Xcode links, it starts in NSExtensionMain,
    # not in the Swift @main. assemble.py adds its Metadata.appintents.
    mkdir -p "$APP/PlugIns/LaunchAppExtension.appex"
    objects o LaunchAppExtension
    job link-LaunchAppExtension "${SLINK[@]}" -emit-executable -application-extension \
        -Xlinker -e -Xlinker _NSExtensionMain "${EXTENSION_RPATHS[@]}" -F "$F" -framework LiveContainerShared \
        "${o[@]}" -o "$APP/PlugIns/LaunchAppExtension.appex/LaunchAppExtension"
fi
finish "linked"

# 3b. Weak-link the iOS 18+ frameworks the SDK autolinks
# into LiveContainerSwiftUI (2.0.0.100): SwiftUICore and
# _PhotosUI_SwiftUI don't exist on iOS 17.5, and a strong
# load command made dlopen fail there, crashing launch.
# -weak_framework can't name SwiftUICore (not an allowed
# client), so flip LC_LOAD_DYLIB to LC_LOAD_WEAK_DYLIB
# in the linked binary, before strip and signing.
"$PYTHON" - "$APP/Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI" <<'PYEOF'
import struct, sys
path = sys.argv[1]
data = bytearray(open(path, 'rb').read())
assert data[:4] == bytes.fromhex('cffaedfe'), 'not a 64-bit Mach-O'
ncmds, sizeofcmds = struct.unpack_from('<II', data, 16)
weak = ('SwiftUICore', '_PhotosUI_SwiftUI')
pos = 32
patched = []
for _ in range(ncmds):
    cmd, size = struct.unpack_from('<II', data, pos)
    if cmd == 0xc:  # LC_LOAD_DYLIB
        name_off = struct.unpack_from('<I', data, pos + 8)[0]
        end = data.index(b'\0', pos + name_off)
        name = data[pos + name_off:end].decode()
        if any(f'/{w}.framework/' in name for w in weak):
            struct.pack_into('<I', data, pos, 0x80000018)  # LC_LOAD_WEAK_DYLIB
            patched.append(name)
    pos += size
open(path, 'wb').write(data)
print('  weak-linked:', ', '.join(patched) or 'none found')
PYEOF

# 4. Strip like an Xcode archive (STRIP_STYLE): executables fully, dylibs of
# their local symbols, and only debug symbols where the project says "debugging"
# (LiveContainerShared and LiveProcess; LiveContainerMain is looked up by name).
strip_style() {
    case "$1" in
        */LiveContainerShared|*/LiveProcess) echo -S ;;
        "$APP/LiveContainer"|*.appex/*) echo --strip-all ;;
        *) echo -x ;;
    esac
}
while IFS= read -r -d '' bin; do
    if [[ "$(head -c 4 "$bin" | od -An -tx1 | tr -d ' \n')" == cffaedfe ]]; then
        llvm-strip "$(strip_style "$bin")" "$bin" || zc_die "llvm-strip failed on $bin"
    fi
done < <(find "$APP" -type f -print0)
echo "  stripped"

# 5. Info.plists, resources, strings, icons and the prebuilt frameworks.
# LCVersionInfo is what the Xcode target's Run Script writes.
export ZC_VERSION_INFO="Release ($GIT_BRANCH/$GIT_COMMIT)"
"$PYTHON" "$ZC_SCRIPTS/assemble.py" "$APP"

# 5b. Strip the host prebuilt frameworks assemble just copied (the step-4
# strip ran before they existed in the app): local symbols only, like the
# other dylibs. SideStoreApp.framework is not stripped — its bytes stay
# exactly as shipped.
for bin in "$APP/Frameworks/OpenSSL.framework/OpenSSL" "$APP/Frameworks/CydiaSubstrate.framework/CydiaSubstrate"; do
    [[ -f "$bin" ]] && llvm-strip -x "$bin" || zc_die "llvm-strip failed on $bin"
done
echo "  stripped prebuilts"

# 6. Ad-hoc sign like Xcode's archive, so the entitlements travel with the IPA.
if [[ "$ZC_ADHOC_SIGN" == 1 ]]; then
    "$PYTHON" "$ZC_SCRIPTS/codesign.py" "$APP"
fi

# 7. Check the bundle and its signatures before packaging it.
"$PYTHON" "$ZC_SCRIPTS/check.py" "$APP"
if [[ "$ZC_ADHOC_SIGN" == 1 ]]; then
    "$PYTHON" "$ZC_SCRIPTS/verify_sig.py" --unsigned-ok "$APP"
fi

# 8. Package.
(cd "$WORK" && zip -qrX9 -y "$ZC_BUILD_DIR/$ZC_IPA_NAME" Payload)

# Size caps (Jonny, 2026-12-20): standalone at most
# 15 MB, +SideStore at most 30 MB — over the cap the
# build fails here, before anything ships.
IPA_BYTES=$(stat -c %s "$ZC_BUILD_DIR/$ZC_IPA_NAME")
if [[ "$ZC_SIDESTORE" == 1 ]]; then
    IPA_CAP=30000000
else
    IPA_CAP=15000000
fi
if (( IPA_BYTES > IPA_CAP )); then
    echo "error: $ZC_IPA_NAME is $IPA_BYTES bytes, over the $IPA_CAP byte cap" >&2
    exit 1
fi
echo "Built $ZC_BUILD_DIR/$ZC_IPA_NAME ($(du -h "$ZC_BUILD_DIR/$ZC_IPA_NAME" | cut -f1)) in $((SECONDS - started))s"
