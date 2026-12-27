#!/usr/bin/env python3
"""
Inject Prism's bundled fonts (e.g. Nunito OFL static weights) into a built Spotify IPA
under Payload/*.app/PrismFonts/ so CTFontManagerRegisterFontsForURL registers them at launch.

Usage:
    scripts/inject-fonts.py <ipa_path> <app_dir_in_ipa> <fonts_dir>

Example:
    scripts/inject-fonts.py out/Prism-1.0.0.ipa Payload/Spotify.app/ design/fonts
"""

import shutil
import sys
import tempfile
import zipfile
from pathlib import Path


def main() -> int:
    if len(sys.argv) != 4:
        print(f"usage: {sys.argv[0]} <ipa_path> <app_dir> <fonts_dir>", file=sys.stderr)
        return 1

    ipa_path = Path(sys.argv[1]).resolve()
    app_dir = sys.argv[2].rstrip("/") + "/"
    fonts_dir = Path(sys.argv[3]).resolve()

    if not ipa_path.is_file():
        print(f"inject-fonts: IPA not found: {ipa_path}", file=sys.stderr)
        return 1
    if not fonts_dir.is_dir():
        print(f"inject-fonts: fonts dir not found: {fonts_dir}", file=sys.stderr)
        return 1

    font_files = sorted(
        p for p in fonts_dir.rglob("*")
        if p.is_file() and p.suffix.lower() in (".ttf", ".otf")
    )
    if not font_files:
        print(f"inject-fonts: no .ttf/.otf files found in {fonts_dir}", file=sys.stderr)
        return 1

    staged_files: dict[str, bytes] = {}
    for fp in font_files:
        staged_files[f"{app_dir}PrismFonts/{fp.name}"] = fp.read_bytes()

    staging = Path(tempfile.mkdtemp(prefix="prism-fonts-"))
    try:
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
        names = ", ".join(p.name for p in font_files)
        print(f"    injected {len(font_files)} bundled fonts ({names}) into {ipa_path.name}")
        return 0
    finally:
        shutil.rmtree(staging, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
