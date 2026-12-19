#!/usr/bin/env python3
"""Inject AltStore appPermissions into a ZC source apps.json from the IPA.

AltStore refuses to install an app whose entitlements/privacy keys are not
declared by the source. Run this after make_apps-style version bumps:

    inject_permissions.py <app.ipa> <apps.json>

Entitlements come from the code signatures of the main app and its appexes
(application-identifier / team-identifier excluded, AltStore ignores them;
get-task-allow only when true). Privacy keys come from the Info.plists of
the main app and appexes, with the main app's usage strings as descriptions.
"""
import json
import plistlib
import struct
import sys
import zipfile

IGNORED_ENTITLEMENTS = {"application-identifier", "com.apple.developer.team-identifier"}


def macho_entitlements(data):
    ents = {}

    def parse_slice(buf, off):
        if len(buf) < off + 32 or struct.unpack_from("<I", buf, off)[0] != 0xFEEDFACF:
            return
        ncmds = struct.unpack_from("<I", buf, off + 16)[0]
        p, cs = off + 32, None
        for _ in range(ncmds):
            cmd, cmdsize = struct.unpack_from("<II", buf, p)
            if cmd == 0x1D:  # LC_CODE_SIGNATURE
                cs = struct.unpack_from("<II", buf, p + 8)
            p += cmdsize
        if not cs:
            return
        blob = buf[off + cs[0]: off + cs[0] + cs[1]]
        if len(blob) < 12 or struct.unpack_from(">I", blob, 0)[0] != 0xFADE0CC0:
            return
        count = struct.unpack_from(">I", blob, 8)[0]
        for i in range(count):
            typ, boff = struct.unpack_from(">II", blob, 12 + i * 8)
            if typ == 5:  # entitlements XML
                elen = struct.unpack_from(">I", blob, boff + 4)[0]
                ents.update(plistlib.loads(blob[boff + 8: boff + elen]))

    magic = struct.unpack_from("<I", data, 0)[0]
    if magic in (0xCAFEBABE, 0xCAFEBABF):
        p = 8
        for _ in range(struct.unpack_from(">I", data, 4)[0]):
            if magic == 0xCAFEBABE:
                off = struct.unpack_from(">I", data, p + 8)[0]
                p += 20
            else:
                off = struct.unpack_from(">Q", data, p + 8)[0]
                p += 32
            parse_slice(data, off)
    else:
        parse_slice(data, 0)
    return ents


def ipa_permissions(path):
    z = zipfile.ZipFile(path)
    bundles = {}
    for n in z.namelist():
        parts = n.split("/")
        if len(parts) >= 3 and parts[0] == "Payload" and parts[1].endswith(".app"):
            key = parts[3] if len(parts) >= 5 and parts[2] == "PlugIns" and parts[3].endswith(".appex") else parts[1]
            bundles.setdefault(key, []).append(n)
    entitlements, privacy = {}, {}
    for bname in sorted(bundles, key=lambda b: (not b.endswith(".app"), b)):
        files = bundles[bname]
        depth = 2 if bname.endswith(".app") else 4
        info = next((f for f in files if f.endswith("Info.plist") and f.count("/") == depth), None)
        pl = plistlib.loads(z.read(info)) if info else {}
        for k, v in pl.items():
            if "UsageDescription" in k and k not in privacy:
                privacy[k] = next(iter(v.values())) if isinstance(v, dict) and v else str(v)
        exe = pl.get("CFBundleExecutable")
        if exe:
            target = next((f for f in files if f.endswith("/" + exe)), None)
            if target:
                entitlements.update(macho_entitlements(z.read(target)))
    names = sorted(
        k for k, v in entitlements.items()
        if k not in IGNORED_ENTITLEMENTS and not (k == "get-task-allow" and v is not True)
    )
    return {"entitlements": names, "privacy": dict(sorted(privacy.items()))}


def main():
    ipa, source = sys.argv[1], sys.argv[2]
    perms = ipa_permissions(ipa)
    d = json.load(open(source))
    app = d["apps"][0]
    app["appPermissions"] = perms
    for v in app.get("versions", []):
        v["appPermissions"] = perms
    json.dump(d, open(source, "w"), ensure_ascii=False, indent=2)
    print(f"{source}: {len(perms['entitlements'])} entitlements, {len(perms['privacy'])} privacy keys")


if __name__ == "__main__":
    main()
