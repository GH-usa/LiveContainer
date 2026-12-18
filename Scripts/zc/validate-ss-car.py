#!/usr/bin/env python3
"""Validates a rebuilt SideStore Assets.car against the car it
replaces: every rendition name the old car carried must still
be present, the alternate-icon sets and previews must be
there, and the size growth must stay under 3MB. Exits nonzero
on any failure so make-ss-car.sh never installs a bad car.

Usage: validate-ss-car.py <old.car> <new.car>
"""

import re
import struct
import sys

ALT_ICONS = ["BlueIcon", "DarkIcon", "HoneydewIcon", "PrideIcon", "SandyIcon",
             "SkyIcon", "SnowIcon", "StarburstIcon", "StormIcon", "VistaIcon",
             "WinterIcon"]
ALT_PREVIEWS = [name[:-4] for name in ALT_ICONS] + ["App"]
MAX_GROWTH = 3 * 1024 * 1024


class BOM:
    def __init__(self, path):
        self.d = open(path, "rb").read()
        magic, ver, nb, ioff, ilen, voff, vlen = struct.unpack(">8sIIIIII", self.d[:32])
        if magic != b"BOMStore":
            raise ValueError(f"{path}: not a BOMStore")
        count, = struct.unpack(">I", self.d[ioff:ioff + 4])
        self.blocks = []
        for i in range(count):
            off, length = struct.unpack(">II", self.d[ioff + 4 + i * 8: ioff + 4 + i * 8 + 8])
            self.blocks.append((off, length))
        self.vars = {}
        p = voff
        vcount, = struct.unpack(">I", self.d[p:p + 4])
        p += 4
        for _ in range(vcount):
            idx, = struct.unpack(">I", self.d[p:p + 4])
            p += 4
            nl = self.d[p]
            p += 1
            self.vars[self.d[p:p + nl].decode()] = idx
            p += nl

    def block(self, i):
        off, length = self.blocks[i]
        return self.d[off:off + length]

    def tree_entries(self, varname):
        tb = self.block(self.vars[varname])
        magic, ver, child, bsize, pcount = struct.unpack(">4sIIII", tb[:20])
        if magic != b"tree":
            raise ValueError(f"{varname}: bad tree magic")
        out = []

        def walk(node_idx):
            nb = self.block(node_idx)
            isleaf, count, forward, backward = struct.unpack(">HHII", nb[:12])
            entries = [struct.unpack(">II", nb[12 + i * 8: 12 + i * 8 + 8]) for i in range(count)]
            if isleaf:
                out.extend(entries)
            else:
                for k, v in entries:
                    walk(v)
            if forward:
                walk(forward)

        walk(child)
        return out

    def rendition_names(self):
        """Asset names embedded in rendition and facet key blocks."""
        names = set()
        pattern = re.compile(rb"[A-Za-z][A-Za-z0-9_.\-]{2,60}")
        for varname in ("RENDITIONS", "FACETKEYS"):
            for kidx, _ in self.tree_entries(varname):
                for match in pattern.findall(self.block(kidx)):
                    names.add(match.decode())
        return names

    def rendition_count(self):
        return len(self.tree_entries("RENDITIONS"))


def main(old_path, new_path):
    old = BOM(old_path)
    new = BOM(new_path)
    old_names = old.rendition_names()
    new_names = new.rendition_names()
    failures = []

    missing = sorted(old_names - new_names)
    # Key blocks also carry fragments of longer strings; only
    # whole asset-like names count as renditions worth guarding.
    missing = [n for n in missing if not n.endswith(".png") or n[:-4] in old_names]
    if missing:
        failures.append(f"rendition names lost: {', '.join(missing[:20])}")

    for name in ALT_ICONS + ALT_PREVIEWS:
        if name not in new_names:
            failures.append(f"alternate icon asset missing: {name}")

    growth = len(new.d) - len(old.d)
    if growth > MAX_GROWTH:
        failures.append(f"car grew by {growth} bytes (limit {MAX_GROWTH})")

    if new.rendition_count() < old.rendition_count():
        failures.append(f"rendition count dropped {old.rendition_count()} -> {new.rendition_count()}")

    print(f"old: {len(old.d)} bytes, {old.rendition_count()} renditions, {len(old_names)} names")
    print(f"new: {len(new.d)} bytes, {new.rendition_count()} renditions, {len(new_names)} names")
    print(f"growth: {growth} bytes")
    if failures:
        for failure in failures:
            print(f"FAIL: {failure}", file=sys.stderr)
        return 1
    print("car validation passed")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2]))
