#!/usr/bin/env python3
"""Vybere přehrávače, které se přeloží do aplikace (zrychlení buildu).

    scripts/select-players.py [--vlc] [--aether]

mpv (přehrávač Fuze) je vždy. Bez --vlc / --aether se z projektu vyjmou odkazy na
VLCKit.xcframework / balíček AetherBridge (AetherEngine); kód je za `#if canImport(...)`,
takže se bez nich přeloží a v Nastavení se tyto přehrávače nenabídnou.
Mění Fuze.xcodeproj jen v pracovní kopii (CI); necommitovat.
"""
import argparse
import re
from pathlib import Path

PROJECT = Path(__file__).resolve().parent.parent / "Fuze.xcodeproj" / "project.pbxproj"


def drop_lines(text: str, needle: str) -> str:
    return "".join(line for line in text.splitlines(keepends=True) if needle not in line)


def drop_blocks(text: str, header: str) -> str:
    # Víceřádkový objekt: řádek s hlavičkou až po jeho uzavírací „};“ na stejném odsazení.
    pattern = re.compile(r"^(\t+)[0-9A-F]{24} /\* " + re.escape(header) + r" \*/ = \{\n.*?^\1\};\n", re.M | re.S)
    return pattern.sub("", text)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--vlc", action="store_true", help="přeložit i VLC (VLCKit)")
    parser.add_argument("--aether", action="store_true", help="přeložit i AetherEngine")
    args = parser.parse_args()
    text = PROJECT.read_text()
    if not args.vlc:
        text = drop_lines(text, "VLCKit.xcframework")
    if not args.aether:
        text = drop_blocks(text, 'XCLocalSwiftPackageReference "Packages/AetherBridge"')
        text = drop_blocks(text, "AetherBridge")
        text = drop_lines(text, "AetherBridge")
    assert text.count("{") == text.count("}"), "nevyvážené závorky v project.pbxproj"
    PROJECT.write_text(text)
    print("Přehrávače: mpv" + (", VLC" if args.vlc else "") + (", AetherEngine" if args.aether else ""))


if __name__ == "__main__":
    main()
