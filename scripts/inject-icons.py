#!/usr/bin/env python3
"""
Inject Prism's alternate app icons and preview thumbnails into a built Spotify IPA
and register them in Info.plist under CFBundleIcons / CFBundleIcons~ipad -> CFBundleAlternateIcons.

Usage:
    scripts/inject-icons.py <ipa_path> <app_dir_in_ipa> <icons_dir>

Example:
    scripts/inject-icons.py out/Prism-0.21.1.ipa Payload/Spotify.app/ design/icons
"""

import os
import plistlib
import shutil
import sys
import tempfile
import zipfile
from pathlib import Path

from PIL import Image

PRIMARY_SLUG = "prism-classic"
ALTERNATES = [
    ("PrismGlassDisc", "prism-glass-disc"),
    ("PrismWaveform", "prism-waveform"),
    ("PrismClearMinimal", "prism-clear-minimal"),
    ("PrismDarkObsidian", "prism-dark-obsidian"),
]


def resize_png(src: Path, dst: Path, size: int) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    with Image.open(src) as img:
        rgba = img.convert("RGBA")
        # Full-bleed opaque RGB app icons for iOS (no alpha channel)
        bg = Image.new("RGB", rgba.size, (0, 0, 0))
        bg.paste(rgba, mask=rgba.split()[3])
        scaled = bg.resize((size, size), Image.Resampling.LANCZOS)
        scaled.save(dst, "PNG", optimize=True)


def register_alternates(info: dict) -> None:
    alt_iphone = {}
    alt_ipad = {}
    for icon_name, _slug in ALTERNATES:
        alt_iphone[icon_name] = {
            "CFBundleIconFiles": [icon_name],
            "UIPrerenderedIcon": False,
        }
        alt_ipad[icon_name] = {
            "CFBundleIconFiles": [f"{icon_name}~ipad", icon_name],
            "UIPrerenderedIcon": False,
        }

    for plist_key, alts in [("CFBundleIcons", alt_iphone), ("CFBundleIcons~ipad", alt_ipad)]:
        section = info.get(plist_key)
        if not isinstance(section, dict):
            section = {}
            info[plist_key] = section
        existing = section.get("CFBundleAlternateIcons")
        if not isinstance(existing, dict):
            existing = {}
            section["CFBundleAlternateIcons"] = existing
        existing.update(alts)


def main() -> int:
    if len(sys.argv) != 4:
        print(f"usage: {sys.argv[0]} <ipa_path> <app_dir> <icons_dir>", file=sys.stderr)
        return 1

    ipa_path = Path(sys.argv[1]).resolve()
    app_dir = sys.argv[2].rstrip("/") + "/"
    icons_dir = Path(sys.argv[3]).resolve()

    if not ipa_path.is_file():
        print(f"inject-icons: IPA not found: {ipa_path}", file=sys.stderr)
        return 1

    # Verify all icon PNGs exist before touching the IPA
    required = [PRIMARY_SLUG] + [slug for _, slug in ALTERNATES]
    for slug in required:
        p = icons_dir / f"{slug}.png"
        if not p.is_file():
            print(f"inject-icons: missing icon source {p}", file=sys.stderr)
            return 1

    plist_member = f"{app_dir}Info.plist"
    staging = Path(tempfile.mkdtemp(prefix="prism-icons-"))
    try:
        with zipfile.ZipFile(ipa_path, "r") as zin:
            if plist_member not in zin.namelist():
                print(f"inject-icons: {plist_member} not found in {ipa_path}", file=sys.stderr)
                return 1
            raw_plist = zin.read(plist_member)

        info = plistlib.loads(raw_plist)
        register_alternates(info)
        new_plist_bytes = plistlib.dumps(info, fmt=plistlib.FMT_BINARY)

        # Build staged icon files to add/replace in Payload/*.app/
        staged_files: dict[str, bytes] = {plist_member: new_plist_bytes}

        # 1) Alternate icon sizes directly in Payload/*.app/ as iOS expects for CFBundleAlternateIcons
        for icon_name, slug in ALTERNATES:
            src = icons_dir / f"{slug}.png"
            for suffix, px in [
                ("@2x.png", 120),
                ("@3x.png", 180),
                ("~ipad@2x.png", 152),
            ]:
                out = staging / f"{icon_name}{suffix}"
                resize_png(src, out, px)
                staged_files[f"{app_dir}{icon_name}{suffix}"] = out.read_bytes()

        # 2) In-app picker preview thumbnails (180x180) for all 5 icons under Payload/*.app/PrismIcons/
        for slug in required:
            src = icons_dir / f"{slug}.png"
            out = staging / "PrismIcons" / f"{slug}.png"
            resize_png(src, out, 180)
            staged_files[f"{app_dir}PrismIcons/{slug}.png"] = out.read_bytes()

        # Rewrite IPA cleanly replacing only Info.plist and any updated icon entries
        tmp_ipa = staging / "repacked.ipa"
        replace_set = set(staged_files.keys())
        with zipfile.ZipFile(ipa_path, "r") as zin, zipfile.ZipFile(tmp_ipa, "w") as zout:
            for item in zin.infolist():
                if item.filename in replace_set:
                    continue
                zout.writestr(item, zin.read(item.filename))
            for member, payload in staged_files.items():
                zi = zipfile.ZipInfo(member)
                zi.compress_type = zipfile.ZIP_DEFLATED
                zi.external_attr = 0o644 << 16
                zout.writestr(zi, payload)

        shutil.move(str(tmp_ipa), str(ipa_path))
        print(f"    injected {len(ALTERNATES)} alternate icons + {len(required)} picker previews into {ipa_path.name}")
        return 0
    finally:
        shutil.rmtree(staging, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
