#!/usr/bin/env python3
"""Turns the binaries build.sh linked into a complete LiveContainer.app, doing the
resource steps Xcode would:

- Info.plist for the app and every framework and extension in it, with the build
  variables filled in from project.pbxproj and its xcconfig files, the
  INFOPLIST_KEY_* settings merged for targets that generate their Info.plist, and
  the keys Xcode adds to every bundle (MinimumOSVersion, platform, device family,
  required arm64, and the SDK the binaries record, ZC_RECORDED_SDK).
- Localizable.xcstrings compiled into <lang>.lproj/Localizable.strings and
  .stringsdict, with English filling in any string a language is missing.
- The app's resources from the Resources folder, the *.lproj folders the Xcode Run
  Script copies, and LCVersionInfo, which that script adds.
- No asset catalog compiler exists on Linux, so the app icon and images become loose
  PNG files, and the app icon's dark and tinted variants ride in the prebuilt
  Assets.car kept beside this script (rebuilt with xtool from the catalog's
  icon sets when they change). Asset catalog colors are skipped (the code
  falls back to system colors).
- The prebuilt OpenSSL and CydiaSubstrate frameworks, without headers.
- The license texts the About page shows, in Licenses/, as the Xcode target's Run
  Script copies them.
- ZC_URL_SCHEME as the main app's first URL scheme, and ZC_DISPLAY_NAME as the
  name of the app and of its share extension, which the share sheet shows.
- LaunchAppExtension's Metadata.appintents, which Xcode extracts from the
  extension's App Intents code and no Linux tool can; it is kept by hand in
  gen/LaunchAppExtension (build.sh stops when that code changes).

Settings come from the environment (see env.sh): ZC_REPO, ZC_BUNDLE_ID,
ZC_DISPLAY_NAME, ZC_URL_SCHEME, ZC_MIN_IOS, ZC_SDK, ZC_SDK_VERSION,
ZC_RECORDED_SDK, ZC_OPENSSL, ZC_VERSION_INFO.

Usage: assemble.py <path to LiveContainer.app>
"""
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys

sys.dont_write_bytecode = True  # keep __pycache__ out of the source tree
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pbxproj  # noqa: E402

ENV = os.environ
REPO = ENV['ZC_REPO']
MIN_IOS = ENV['ZC_MIN_IOS']
SDK_VERSION = ENV['ZC_SDK_VERSION']
RECORDED_SDK = ENV['ZC_RECORDED_SDK']
GEN = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'gen')
PROJECT = pbxproj.Project(REPO)
# The app's bundle ID comes from this xcconfig variable; extensions append to it.
OVERRIDES = {'LIVECONTAINER_BUNDLE_IDENTIFIER': ENV['ZC_BUNDLE_ID']}
URL_SCHEME = ENV.get('ZC_URL_SCHEME') or 'zcontainer'
# The license texts the About page shows (LCLicense.swift), named as the app's
# Licenses folder holds them, from each project's own LICENSE file. The Xcode
# target's Run Script copies the same files, and every .txt in Resources/Licenses
# (the licenses the source doesn't otherwise hold) after them.
LICENSES = {
    'zContainer.txt': 'LICENSE',
    'OpenSSL.txt': 'OpenSSL/LICENSE.txt',
    'ElleKit.txt': 'Resources/Frameworks/CydiaSubstrate.framework/LICENSE',
    'litehook.txt': 'litehook/LICENSE',
    'StikJIT.txt': 'Dependencies/StikJIT-LICENSE.txt',
}
LICENSES_FOLDER = 'Resources/Licenses'
PACKAGE_TYPES = {
    'com.apple.product-type.application': 'APPL',
    'com.apple.product-type.framework': 'FMWK',
    'com.apple.product-type.app-extension': 'XPC!',
    'com.apple.product-type.extensionkit-extension': 'XPC!',
}


def fail(message):
    sys.exit(f'error: {message}')


def note(message):
    print(f'  {message}')


def write_plist(path, data):
    with open(path, 'wb') as f:
        plistlib.dump(data, f, fmt=plistlib.FMT_BINARY, sort_keys=True)


def read_plist(path):
    with open(path, 'rb') as f:
        return plistlib.load(f)


# Info.plist

def sdk_build():
    try:
        return read_plist(os.path.join(ENV['ZC_SDK'], 'System/Library/CoreServices/SystemVersion.plist'))['ProductBuildVersion']
    except (OSError, KeyError):
        return None


SDK_BUILD = sdk_build()


def substitute(value, settings):
    if isinstance(value, str):
        return settings.expand(value)
    if isinstance(value, list):
        return [substitute(v, settings) for v in value]
    if isinstance(value, dict):
        return {k: substitute(v, settings) for k, v in value.items()}
    return value


def infoplist_keys(settings):
    """The INFOPLIST_KEY_* build settings as Info.plist entries, typed the way
    Xcode types them."""
    out = {}
    for name in settings.keys():
        if not name.startswith('INFOPLIST_KEY_'):
            continue
        key = name[len('INFOPLIST_KEY_'):]
        value = settings.get(name, '')
        if value == '':
            continue  # Xcode leaves out empty values
        if key.endswith('Dictionary'):
            # A build setting can't hold a dictionary, and Xcode drops these: the
            # project sets NSLocationTemporaryUsageDescriptionDictionary to a
            # string, where CoreLocation expects a dictionary.
            continue
        if key.endswith('_Generation'):
            fail(f'{name} is not supported by assemble.py yet; add it')
        key = re.sub(r'_iPad$', '~ipad', re.sub(r'_iPhone$', '~iphone', key))
        if key.startswith('UISupportedInterfaceOrientations'):
            value = value.split()
        elif value in ('YES', 'NO'):
            value = value == 'YES'
        out[key] = value
    return out


def bundle_keys(settings):
    """Keys Xcode adds to every bundle's Info.plist when it processes it. The SDK
    keys name the SDK the binaries record (ZC_RECORDED_SDK); its build number is
    only known when that is the SDK in use."""
    keys = {
        'CFBundleSupportedPlatforms': ['iPhoneOS'],
        'MinimumOSVersion': MIN_IOS,
        'UIDeviceFamily': [int(x) for x in settings.get('TARGETED_DEVICE_FAMILY', '1,2').split(',')],
        'UIRequiredDeviceCapabilities': ['arm64'],
        'DTPlatformName': 'iphoneos',
        'DTPlatformVersion': RECORDED_SDK,
        'DTSDKName': f'iphoneos{RECORDED_SDK}',
    }
    if SDK_BUILD and RECORDED_SDK == SDK_VERSION:
        keys['DTSDKBuild'] = SDK_BUILD
    return keys


def make_info_plist(target_name, bundle_dir):
    target = PROJECT.target(target_name)
    settings = PROJECT.settings(target_name, OVERRIDES)
    package_type = PACKAGE_TYPES[target['productType']]
    info = {}
    if settings.get('GENERATE_INFOPLIST_FILE') == 'YES':
        info.update({
            'CFBundleDevelopmentRegion': settings.get('DEVELOPMENT_LANGUAGE'),
            'CFBundleExecutable': settings.get('EXECUTABLE_NAME'),
            'CFBundleIdentifier': settings.get('PRODUCT_BUNDLE_IDENTIFIER'),
            'CFBundleInfoDictionaryVersion': '6.0',
            'CFBundleName': settings.get('PRODUCT_NAME'),
            'CFBundlePackageType': package_type,
            'CFBundleShortVersionString': settings.get('MARKETING_VERSION'),
            'CFBundleVersion': settings.get('CURRENT_PROJECT_VERSION'),
        })
        info.update(infoplist_keys(settings))
    template = settings.get('INFOPLIST_FILE')
    if template:
        info.update(substitute(read_plist(os.path.join(REPO, template)), settings))
    info.update(bundle_keys(settings))
    exe = info.get('CFBundleExecutable')
    if not exe or not os.path.isfile(os.path.join(bundle_dir, exe)):
        fail(f'{bundle_dir}: CFBundleExecutable {exe!r} was not built')
    return info


def main_app_plist(app):
    info = make_info_plist('LiveContainer', app)
    # The loose icon files are named the way actool lists them, keeping the
    # array shapes LCUtils.m edits for the grey multi-LiveContainer icon.
    # The prebuilt Assets.car (Scripts/zc/Assets.car, copied in by
    # copy_resources) carries the icon's dark and tinted variants, which
    # loose files can't: naming it here is what makes iOS pick the black
    # icon in Dark Mode, as the Xcode build's own catalog does.
    info.pop('CFBundleIconName', None)
    # The primary icon is ZCAppIcon (renamed from AppIcon so iOS drops
    # its cached artwork when the icon changes).
    primary = {'CFBundleIconFiles': ['ZCAppIcon60x60']}
    primary_pad = {'CFBundleIconFiles': ['ZCAppIcon60x60', 'ZCAppIcon76x76', 'ZCAppIcon83.5x83.5']}
    if os.path.isfile(os.path.join(app, 'Assets.car')):
        primary['CFBundleIconName'] = 'ZCAppIcon'
        primary_pad['CFBundleIconName'] = 'ZCAppIcon'
    info['CFBundleIcons'] = {'CFBundlePrimaryIcon': primary}
    # ZCAppIcon83.5x83.5 is the iPad Pro and other all-screen iPads' Home Screen size.
    info['CFBundleIcons~ipad'] = {'CFBundlePrimaryIcon': primary_pad}
    info['CFBundleIconFile'] = 'ZCAppIcon'
    names = alternate_icon_names()
    if names:
        info['CFBundleIcons']['CFBundleAlternateIcons'] = {
            name: {'CFBundleIconFiles': [f'AppIcon{name}60x60']} for name in names}
        info['CFBundleIcons~ipad']['CFBundleAlternateIcons'] = {
            name: {'CFBundleIconFiles': [f'AppIcon{name}60x60', f'AppIcon{name}76x76', f'AppIcon{name}83.5x83.5']}
            for name in names}
    # What the Xcode target's Run Script adds: "$CONFIGURATION ($BRANCH/$COMMIT)".
    info['LCVersionInfo'] = ENV.get('ZC_VERSION_INFO') or 'Release (unknown/unknown)'
    if ENV.get('ZC_DISPLAY_NAME'):
        info['CFBundleDisplayName'] = ENV['ZC_DISPLAY_NAME']
    set_url_scheme(info)
    if ENV.get('ZC_SIDESTORE', '1') == '1':
        # sidestore:// links from other apps land here; the guest hooks
        # hand them to the built-in SideStore. The backup scheme is
        # SideStore's own (sidestore-<bundle id>).
        bundle_id = info['CFBundleIdentifier']
        info.setdefault('CFBundleURLTypes', []).append(
            {'CFBundleURLName': f'{bundle_id}.sidestoreurlscheme', 'CFBundleURLSchemes': ['sidestore']})
        info['CFBundleURLTypes'].append(
            {'CFBundleURLName': f'{bundle_id}.sidestorebackupurlscheme', 'CFBundleURLSchemes': [f'sidestore-{bundle_id}']})
        queried = info.setdefault('LSApplicationQueriesSchemes', [])
        if 'sidestore' not in queried:
            queried.append('sidestore')
    else:
        # The standalone build carries no SideStore: its app-group
        # declaration and its VPN probe scheme come out.
        info.pop('ALTAppGroups', None)
        queried = info.get('LSApplicationQueriesSchemes', [])
        info['LSApplicationQueriesSchemes'] = [q for q in queried if q != 'localdevvpn']
    write_plist(os.path.join(app, 'Info.plist'), info)
    with open(os.path.join(app, 'PkgInfo'), 'w') as f:
        f.write('APPL????')
    note(f'Info.plist: {info["CFBundleIdentifier"]}, "{info.get("CFBundleDisplayName")}", {URL_SCHEME}://, '
         f'{info["LCVersionInfo"]}')


def set_url_scheme(info):
    """ZC_URL_SCHEME in place of the scheme the Info.plist declares first, which
    the app reads as its own (LCSharedUtils.hostAppUrlScheme), and in the
    queried schemes, where the app asks about itself."""
    types = info.get('CFBundleURLTypes') or [{}]
    schemes = types[0].get('CFBundleURLSchemes') or []
    if not schemes:
        fail('Info.plist: the first CFBundleURLTypes entry declares no URL scheme')
    old = schemes[0]
    schemes[0] = URL_SCHEME
    info['LSApplicationQueriesSchemes'] = [URL_SCHEME if s == old else s
                                           for s in info.get('LSApplicationQueriesSchemes', [])]


def nested_bundles(app):
    """(target name, bundle path) for every framework and extension build.sh made."""
    out = []
    for folder, suffix in (('Frameworks', '.framework'), ('PlugIns', '.appex'), ('Extensions', '.appex')):
        root = os.path.join(app, folder)
        if not os.path.isdir(root):
            continue
        for entry in sorted(os.listdir(root)):
            if entry.endswith(suffix) and entry[:-len(suffix)] in {t['name'] for t in PROJECT.targets()}:
                out.append((entry[:-len(suffix)], os.path.join(root, entry)))
    # The ZCJIT module seed rides in Frameworks/ (2.0.0.21);
    # the Frameworks scan above already lists it when the
    # project names it as a target, so only add it here when
    # it does not.
    zcjit = os.path.join(app, 'Frameworks', 'ZCJIT.framework')
    if os.path.isdir(zcjit) and all(path != zcjit for _, path in out):
        out.append(('ZCJIT', zcjit))
    return out


# Prebuilt frameworks, embedded the way Xcode's "Remove Headers on Copy" does.

def copy_prebuilt(app):
    prebuilt = [os.path.join(ENV['ZC_OPENSSL'], 'OpenSSL.framework'),  # OpenSSL.xcframework's ios-arm64 slice
                os.path.join(REPO, 'Resources/Frameworks/CydiaSubstrate.framework')]
    if ENV.get('ZC_SIDESTORE', '1') == '1':
        # The combined build's built-in SideStore (prebuilt, dylibified;
        # its Info.plist carries no ALTAppGroups, so its CoreData store
        # follows the app-group path SideStoreHooks redirects).
        prebuilt.append(os.path.join(REPO, 'Resources/Frameworks/SideStoreApp.framework'))
    for src in prebuilt:
        dst = os.path.join(app, 'Frameworks', os.path.basename(src))
        shutil.rmtree(dst, ignore_errors=True)
        shutil.copytree(src, dst, ignore=shutil.ignore_patterns('Headers', 'PrivateHeaders', 'Modules', '_CodeSignature'))
        note(f'Frameworks/{os.path.basename(src)} (prebuilt)')
    if ENV.get('ZC_SIDESTORE', '1') == '1':
        # Prebuilt binaries may arrive without the execute bit (the
        # repository stores them as plain blobs); dyld needs it.
        os.chmod(os.path.join(app, 'Frameworks', 'SideStoreApp.framework', 'SideStore'), 0o755)
        # The original SideStoreTranslator module rides in
        # Frameworks/ (2.0.0.21; bundle root in 2.0.0.12-.20).
        # Since 2.0.0.29 this copy is the payload: the host
        # assist loads it into the SideStore guest directly,
        # gated by the Settings > General toggle. Bytes are
        # Jonny's original (md5 2aa692451b905a90056630973cd1e734).
        shutil.copyfile(os.path.join(REPO, 'Resources/Frameworks/SideStoreTranslator.dylib'),
                        os.path.join(app, 'Frameworks', 'SideStoreTranslator.dylib'))
        note('Frameworks/SideStoreTranslator.dylib (bundled original, loaded built-in by the host assist)')
    # The built-in JIT module seed rides in Frameworks/ in
    # both variants (2.0.0.21); the host seeds it into
    # ZCModules/StikJIT once (Tweaks before 2.0.0.29).
    # StikJIT.framework embeds inside it, headers and
    # modules stripped like the other prebuilts.
    zcjit = os.path.join(app, 'Frameworks', 'ZCJIT.framework')
    if os.path.isdir(zcjit):
        dst = os.path.join(zcjit, 'Frameworks', 'StikJIT.framework')
        shutil.rmtree(dst, ignore_errors=True)
        shutil.copytree(os.path.join(REPO, 'Dependencies/StikJIT.xcframework/ios-arm64/StikJIT.framework'),
                        dst, ignore=shutil.ignore_patterns('Headers', 'PrivateHeaders', 'Modules', '_CodeSignature'))
        os.chmod(os.path.join(dst, 'StikJIT'), 0o755)
        # ZCJIT sources live in LCTweaks; build.sh fetches the
        # pinned copy and passes its folder as ZC_ZCJIT_SRC.
        zcjit_src = os.environ.get('ZC_ZCJIT_SRC') or os.path.join(REPO, 'ZCJIT')
        shutil.copyfile(os.path.join(zcjit_src, 'ZCJIT.framework.module.json'),
                        os.path.join(app, 'ZCJIT.framework.module.json'))
        note('ZCJIT.framework (built-in JIT module seed, StikJIT 2.0.1 embedded)')


# License texts

def copy_licenses(app):
    dst = os.path.join(app, 'Licenses')
    os.makedirs(dst, exist_ok=True)
    sources = dict(LICENSES)
    folder = os.path.join(REPO, LICENSES_FOLDER)
    for entry in sorted(os.listdir(folder)):
        if entry.endswith('.txt'):
            sources[entry] = os.path.join(LICENSES_FOLDER, entry)
    for name, src in sources.items():
        path = os.path.join(REPO, src)
        if not os.path.isfile(path):
            fail(f'{src} is missing (the license text for Licenses/{name})')
        shutil.copyfile(path, os.path.join(dst, name))
    note(f'Licenses/: {", ".join(sorted(sources))}')


# String catalog

FORMAT_SPEC = re.compile(r'%(?:\d+\$)?[-+ 0#]*\d*(?:\.\d+)?(hh|h|ll|l|q|z|t|j)?([@dDuUxXoOfeEgGcCsSpaA])')


def value_type(text, key):
    found = FORMAT_SPEC.findall(text)
    if len(found) != 1:
        fail(f'Localizable.xcstrings: plural form of {key!r} needs exactly one format specifier, has {len(found)}')
    return ''.join(found[0])


def plural_forms(variations, key):
    if set(variations) != {'plural'}:
        fail(f'Localizable.xcstrings: {key!r} uses {sorted(variations)} variations; only plural is supported')
    return {form: v['stringUnit']['value'] for form, v in variations['plural'].items()}


def compile_entry(key, loc):
    """One catalog localization as ('strings', text) or ('stringsdict', dict)."""
    if 'variations' in loc:
        forms = plural_forms(loc['variations'], key)
        spec = value_type(forms.get('other') or next(iter(forms.values())), key)
        return 'stringsdict', {
            'NSStringLocalizedFormatKey': '%#@value@',
            'value': {'NSStringFormatSpecTypeKey': 'NSStringPluralRuleType', 'NSStringFormatValueTypeKey': spec, **forms},
        }
    text = loc['stringUnit']['value']
    if 'substitutions' not in loc:
        return 'strings', text
    entry = {}
    for name, sub in loc['substitutions'].items():
        num, spec = sub.get('argNum', 1), sub.get('formatSpecifier', 'lld')
        forms = plural_forms(sub['variations'], key)
        entry[name] = {'NSStringFormatSpecTypeKey': 'NSStringPluralRuleType', 'NSStringFormatValueTypeKey': spec,
                       **{f: t.replace('%arg', f'%{num}${spec}') for f, t in forms.items()}}
        text = re.sub(r'%#@' + re.escape(name) + '@', f'%{num}$#@{name}@', text)
    entry['NSStringLocalizedFormatKey'] = text
    return 'stringsdict', entry


def compile_string_catalog(app, path):
    with open(path, encoding='utf-8') as f:
        catalog = json.load(f)
    source = catalog.get('sourceLanguage', 'en')
    entries = catalog['strings']
    languages = sorted({lang for e in entries.values() for lang in e.get('localizations', {})} | {source})
    fallbacks = []
    for lang in languages:
        strings, plurals, filled = {}, {}, 0
        for key, entry in entries.items():
            locs = entry.get('localizations', {})
            loc = locs.get(lang)
            if loc is None:
                loc = locs.get(source)
                filled += 1
            if loc is None:
                strings[key] = key  # Xcode's fallback for a key nobody localized
                continue
            kind, value = compile_entry(key, loc)
            (strings if kind == 'strings' else plurals)[key] = value
        folder = os.path.join(app, f'{lang}.lproj')
        os.makedirs(folder, exist_ok=True)
        write_plist(os.path.join(folder, 'Localizable.strings'), strings)
        if plurals:
            write_plist(os.path.join(folder, 'Localizable.stringsdict'), plurals)
        if filled and lang != source:
            fallbacks.append(f'{lang} {filled}')
    note(f'{os.path.basename(path)}: {len(entries)} keys in {len(languages)} languages')
    if fallbacks:
        note(f'untranslated strings filled in from {source}: {", ".join(fallbacks)}')


# The icons Settings > Home Screen offers instead of the app icon

ALTERNATE_ICONS = os.path.join(REPO, 'Resources', 'AppIcons')


def alternate_icon_names():
    """The name iOS switches to for each icon Scripts/zc/art/render-icon.sh
    rendered into Resources/AppIcons, like OG for AppIconOG60x60@2x.png."""
    if not os.path.isdir(ALTERNATE_ICONS):
        return []
    found = (re.fullmatch(r'AppIcon(\w+)60x60@2x\.png', f) for f in os.listdir(ALTERNATE_ICONS))
    return sorted({m.group(1) for m in found if m})


def copy_alternate_icons(app):
    """Copies the icons into the app's root, where iOS looks for the files
    CFBundleAlternateIcons names."""
    if not os.path.isdir(ALTERNATE_ICONS):
        return
    files = sorted(f for f in os.listdir(ALTERNATE_ICONS) if f.endswith('.png'))
    for name in files:
        shutil.copyfile(os.path.join(ALTERNATE_ICONS, name), os.path.join(app, name))
    note(f'Resources/AppIcons: {len(files)} alternate icon PNGs ({", ".join(alternate_icon_names())})')


# Asset catalog (no actool on Linux)

def magick(*args):
    tool = shutil.which('magick') or shutil.which('convert')
    subprocess.run([tool, *args], check=True)


def app_icon_source(appiconset):
    with open(os.path.join(appiconset, 'Contents.json'), encoding='utf-8') as f:
        images = json.load(f)['images']
    for image in images:
        if image.get('filename') and not image.get('appearances') and image.get('idiom') in ('universal', 'ios-marketing'):
            return os.path.join(appiconset, image['filename'])
    fail(f'{appiconset}: no light-appearance universal icon')


def copy_prebuilt_assets_car(app):
    """Copies the prebuilt Assets.car holding the icon sets (ZCAppIcon with its
    dark and tinted variants, and AppIconGrey) into the app, where
    main_app_plist then names it. The car is rebuilt by make-assets-car.sh
    when the icon sets change; without it the icon would keep its light
    variant in Dark Mode, so its absence stops the build instead."""
    car = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'Assets.car')
    if not os.path.isfile(car):
        fail('Scripts/zc/Assets.car is missing; run Scripts/zc/make-assets-car.sh to rebuild it')
    shutil.copyfile(car, os.path.join(app, 'Assets.car'))
    note('Assets.car: prebuilt icon catalog (dark and tinted variants)')
    # The launch storyboard carries the icon itself
    # (2.0.0.49): the system's first frame is the
    # ZCLaunchBackground field with ZCLaunchIcon on it
    # (light or dark variant, resolved from this car),
    # so the icon is on screen from the tap, not from
    # whenever the app finishes starting. The opening
    # cover's first frame repeats that exact frame and
    # its single zoom-through is the whole animation:
    # no blank dwell, no held beat, nothing between
    # the tap and the Home Screen but the transition.
    storyboard = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'LaunchScreen.storyboardc')
    if not os.path.isdir(storyboard):
        fail('Scripts/zc/LaunchScreen.storyboardc is missing; run Scripts/zc/make-assets-car.sh to rebuild it')
    shutil.copytree(storyboard, os.path.join(app, 'LaunchScreen.storyboardc'))
    note('LaunchScreen.storyboardc: launch screen with the icon in the first frame')


def compile_asset_catalog(app, catalog, icon_name):
    skipped = []
    for entry in sorted(os.listdir(catalog)):
        path = os.path.join(catalog, entry)
        name, kind = os.path.splitext(entry)
        if kind == '.appiconset' and name == icon_name:
            src = app_icon_source(path)
            for out, px in (('ZCAppIcon60x60@2x.png', 120), ('ZCAppIcon60x60@3x.png', 180),
                            ('ZCAppIcon76x76@2x~ipad.png', 152), ('ZCAppIcon83.5x83.5@2x~ipad.png', 167),
                            ('ZCAppIcon.png', 1024)):
                magick(src, '-resize', f'{px}x{px}', '-strip', os.path.join(app, out))
            note(f'{entry}: loose ZCAppIcon PNGs')
            copy_prebuilt_assets_car(app)
        elif kind == '.imageset':
            # Imagesets the prebuilt car already holds
            # need no loose copy (2.0.0.48): the default
            # wallpapers ride in the car (2.65 MB of
            # duplicates gone), and ZCLaunchIcon rides
            # in the car too — the launch storyboard
            # and the opening cover both resolve it
            # there (2.0.0.49).
            if name in ('DefaultWallpaperPhone', 'DefaultWallpaperPad', 'ZCLaunchIcon'):
                note(f'{entry}: in the prebuilt car, no loose copy')
                continue
            with open(os.path.join(path, 'Contents.json'), encoding='utf-8') as f:
                images = json.load(f)['images']
            for image in images:
                if 'filename' not in image:
                    continue
                scale = image.get('scale', '1x')
                out = os.path.join(app, f'{name}.png' if scale == '1x' else f'{name}@{scale}.png')
                if not os.path.exists(out):
                    shutil.copyfile(os.path.join(path, image['filename']), out)
        elif kind in ('.colorset', '.appiconset'):
            skipped.append(entry)
        elif os.path.isdir(path):
            fail(f'{path}: assemble.py does not handle {kind or "folder"} entries in asset catalogs')
    if skipped:
        note(f'not compiled on Linux (the prebuilt Assets.car holds the icon sets): {", ".join(skipped)}')


# The app's resources, as the Xcode project assigns them.

def app_resources():
    """Files in synced folders that the Xcode project adds to the LiveContainer
    target (the Resources folder belongs to no target and lists its members)."""
    app_target = PROJECT.target('LiveContainer')
    owned = {g for t in PROJECT.targets() for g in t.get('fileSystemSynchronizedGroups', [])}
    out = []
    for ident, o in PROJECT.objects.items():
        if o['isa'] != 'PBXFileSystemSynchronizedRootGroup' or ident in owned:
            continue
        for ex in o.get('exceptions', []):
            ex = PROJECT.obj(ex)
            if ex['isa'] == 'PBXFileSystemSynchronizedBuildFileExceptionSet' and \
                    PROJECT.obj(ex['target']) is app_target:
                out += [os.path.join(REPO, o['path'], m) for m in ex['membershipExceptions']]
    return out


def copy_resources(app):
    settings = PROJECT.settings('LiveContainer', OVERRIDES)
    icon_name = settings.get('ASSETCATALOG_COMPILER_APPICON_NAME', 'ZCAppIcon')
    for src in app_resources():
        name = os.path.basename(src)
        if name.endswith('.xcassets'):
            compile_asset_catalog(app, src, icon_name)
        elif name.endswith('.xcstrings'):
            compile_string_catalog(app, src)
        elif os.path.isdir(src):
            shutil.copytree(src, os.path.join(app, name), dirs_exist_ok=True)
        else:
            shutil.copyfile(src, os.path.join(app, name))
    # The Run Script's `cp -n -r Resources/*.lproj`: InfoPlist.strings for each language.
    res = os.path.join(REPO, 'Resources')
    for entry in sorted(os.listdir(res)):
        if entry.endswith('.lproj'):
            for root, _, files in os.walk(os.path.join(res, entry)):
                dst_dir = os.path.join(app, os.path.relpath(root, res))
                os.makedirs(dst_dir, exist_ok=True)
                for f in files:
                    if not os.path.exists(os.path.join(dst_dir, f)):
                        shutil.copyfile(os.path.join(root, f), os.path.join(dst_dir, f))
    copy_alternate_icons(app)


def check_no_variables(app):
    bad = []
    for root, _, files in os.walk(app):
        for f in files:
            if f == 'Info.plist':
                path = os.path.join(root, f)
                if re.search(rb'\$[({][A-Za-z_]', open(path, 'rb').read()):
                    bad.append(os.path.relpath(path, app))
    if bad:
        fail('unresolved $(...) build variables left in ' + ', '.join(bad))


def copy_sidestore_intents(app):
    """SideStore's App Intents metadata at the app root, where iOS reads
    the host app's intents. The two refresh intents are reimplemented by
    SideStoreSupport in the host process, so their mangled type names
    point at that module; the rest resolve inside the SideStore guest."""
    src = os.path.join(REPO, 'Resources/Frameworks/SideStoreApp.framework/Metadata.appintents')
    if not os.path.isdir(src):
        fail('SideStoreApp.framework/Metadata.appintents is missing')
    dst = os.path.join(app, 'Metadata.appintents')
    shutil.copytree(src, dst, dirs_exist_ok=True)
    actions_path = os.path.join(dst, 'extract.actionsdata')
    with open(actions_path, encoding='utf-8') as f:
        actions = json.load(f)
    renamed = 0
    for action in actions.get('actions', {}).values():
        name = action.get('mangledTypeNameV2', '')
        if name in ('9SideStore26RefreshAllAppsWidgetIntentV', '9SideStore20RefreshAllAppsIntentV'):
            action['mangledTypeNameV2'] = name.replace('9SideStore', '16SideStoreSupport', 1)
            renamed += 1
    if renamed != 2:
        fail(f'SideStore intents metadata: expected 2 refresh intents to rename, found {renamed}')
    with open(actions_path, 'w', encoding='utf-8') as f:
        json.dump(actions, f, separators=(',', ':'), sort_keys=False)
    note('Metadata.appintents (SideStore, refresh intents -> SideStoreSupport)')


def make_zcdroid_stub(app):
    """The ZCDroid placeholder guest's Info.plist and icons
    (2.0.0.24). build.sh linked its executable into
    ZCDroidStub.app; the plist names it with the core's
    bundle ID and URL scheme and carries the ZCDroidStub
    marker the host reads to tell placeholder from core.
    The version is the placeholder's own, never the core's:
    the host shows it as not installed."""
    stub = os.path.join(app, 'ZCDroidStub.app')
    if not os.path.isfile(os.path.join(stub, 'ZCDroidStub')):
        fail('ZCDroidStub.app/ZCDroidStub was not built')
    info = {
        'CFBundleDevelopmentRegion': 'en',
        'CFBundleDisplayName': 'ZCDroid',
        'CFBundleExecutable': 'ZCDroidStub',
        'CFBundleIdentifier': 'com.jonny.zcdroid',
        'CFBundleInfoDictionaryVersion': '6.0',
        'CFBundleName': 'ZCDroid',
        'CFBundlePackageType': 'APPL',
        'CFBundleShortVersionString': '0.0.0',
        'CFBundleVersion': '0',
        'CFBundleURLTypes': [
            {'CFBundleURLName': 'com.jonny.zcdroid.urlscheme', 'CFBundleURLSchemes': ['zcdroid']},
        ],
        'CFBundleIcons': {'CFBundlePrimaryIcon': {'CFBundleIconFiles': ['AppIcon60x60']}},
        'CFBundleIcons~ipad': {'CFBundlePrimaryIcon': {'CFBundleIconFiles': ['AppIcon60x60']}},
        'CFBundleIconFile': 'AppIcon60x60',
        'ZCDroidStub': True,
    }
    info.update(bundle_keys({}))
    write_plist(os.path.join(stub, 'Info.plist'), info)
    with open(os.path.join(stub, 'PkgInfo'), 'w') as f:
        f.write('APPL????')
    for name in ('AppIcon60x60@2x.png', 'AppIcon60x60@3x.png'):
        shutil.copyfile(os.path.join(REPO, 'ZCDroidStub', name), os.path.join(stub, name))
    note('ZCDroidStub.app: com.jonny.zcdroid placeholder guest')


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__.strip())
    app = os.path.abspath(sys.argv[1])
    copy_prebuilt(app)
    make_zcdroid_stub(app)
    for target_name, bundle in nested_bundles(app):
        info = make_info_plist(target_name, bundle)
        if target_name == 'ZCJIT':
            info['MinimumOSVersion'] = '17.4'  # StikJIT 2.0.1's floor
        if target_name == 'ShareExtension' and ENV.get('ZC_DISPLAY_NAME'):
            info['CFBundleDisplayName'] = ENV['ZC_DISPLAY_NAME']  # the share sheet names the app by it
        write_plist(os.path.join(bundle, 'Info.plist'), info)
        note(f'{os.path.relpath(bundle, app)}: {info["CFBundleIdentifier"]}')
        intents = os.path.join(GEN, target_name, 'Metadata.appintents')
        if os.path.isdir(intents):
            shutil.copytree(intents, os.path.join(bundle, 'Metadata.appintents'), dirs_exist_ok=True)
            note(f'{os.path.relpath(bundle, app)}/Metadata.appintents (from Scripts/zc/gen/{target_name})')
    copy_resources(app)
    copy_licenses(app)
    if ENV.get('ZC_SIDESTORE', '1') == '1':
        copy_sidestore_intents(app)
    main_app_plist(app)
    check_no_variables(app)


if __name__ == '__main__':
    main()
