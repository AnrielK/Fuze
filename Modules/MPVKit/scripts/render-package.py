#!/usr/bin/env python3
"""Sestaví Modules/MPVKit/Package.swift z výsledku buildu.

Knihovny zkompilované v tomhle buildu (libmpv, FFmpeg) jsou v <dist>/<Jméno>.xcframework.zip.
Ostatní (libass, libplacebo, libdovi, MoltenVK, …) se berou ze stejných vydání jako v mpv-build
a zkopírují se do <upload>, aby Fuze nezáviselo na cizích vydáních, která se můžou smazat.
Všechno se pak nahraje do jednoho vydání Fuze a Package.swift odkazuje jen na ně.

render-package.py <checkout mpv-build> <dist/release> <upload> <base URL vydání> <Modules/MPVKit>
"""
import hashlib
import re
import shutil
import sys
import urllib.request
from pathlib import Path

upstream, dist, upload, base_url, module = map(Path, sys.argv[1:6])
base_url = str(sys.argv[4]).rstrip("/")
upload.mkdir(parents=True, exist_ok=True)

source = (upstream / "Package.swift").read_text()
binary = re.compile(
    r'\.binaryTarget\(\s*name:\s*"(?P<name>[^"]+)",\s*url:\s*"(?P<url>[^"]+)",\s*checksum:\s*"(?P<sum>[0-9a-f]+)"\s*\)'
)
targets = [m.groupdict() for m in binary.finditer(source)]
assert targets, "v Package.swift mpv-build nejsou binaryTarget"

# Jen pro macOS (Lua skripty); iOS build je nemá.
SKIP = {"Libluajit"}


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


# Hlavičky, které Swift do modulu nesmí brát (odkazují na knihovny jiných platforem; driver
# mpv-build v FFmpeg 8 nevynechává hwcontext_amf.h a modul Libavutil se pak v appce nepřeloží).
EXCLUDE = {"Libavutil": ["hwcontext_amf"]}


def fix_modulemap(path: Path, headers: list) -> None:
    import zipfile

    tmp = path.with_suffix(".tmp")
    with zipfile.ZipFile(path) as src, zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED) as dst:
        for info in src.infolist():
            data = src.read(info)
            if info.filename.endswith("Modules/module.modulemap"):
                text = data.decode()
                for header in headers:
                    line = f'    exclude header "{header}.h"\n'
                    if line not in text:
                        text = text.replace("    export *", line + "    export *", 1)
                data = text.encode()
            dst.writestr(info, data)
    tmp.replace(path)


lines = []
for t in targets:
    name = t["name"]
    if name in SKIP:
        continue
    file = f"{name}.xcframework.zip"
    built = dist / file
    target = upload / file
    if built.exists():
        shutil.copyfile(built, target)
        origin = "zkompilováno"
        if name in EXCLUDE:
            fix_modulemap(target, EXCLUDE[name])
    else:
        print(f"stahuji {name} z {t['url']}", flush=True)
        urllib.request.urlretrieve(t["url"], target)
        if sha256(target) != t["sum"]:
            sys.exit(f"{name}: kontrolní součet nesedí s Package.swift mpv-build")
        origin = "převzato"
    checksum = sha256(target)  # SwiftPM: SHA-256 zipu (= swift package compute-checksum)
    print(f"{name}: {origin}, {checksum}")
    lines.append(
        f'        .binaryTarget(\n'
        f'            name: "{name}",\n'
        f'            url: "{base_url}/{file}",\n'
        f'            checksum: "{checksum}"\n'
        f'        ),'
    )

# Cílové targety _MPVKit a _FFmpeg (závislosti a linkování) převezme ze zdroje beze změny,
# jen _MPVKit se jmenuje MPVKit (appka dělá `import MPVKit`) a bez Lua.
def block(name: str) -> str:
    start = source.index(f'name: "{name}"')
    start = source.rindex(".target(", 0, start)
    depth = 0
    for i in range(start, len(source)):
        if source[i] == "(":
            depth += 1
        elif source[i] == ")":
            depth -= 1
            if depth == 0:
                return source[start : i + 1]
    raise ValueError(name)


mpvkit = block("_MPVKit")
mpvkit = mpvkit.replace('name: "_MPVKit"', 'name: "MPVKit"').replace('path: "Sources/_MPVKit"', 'path: "Sources/MPVKit"')
mpvkit = re.sub(r',?\s*\.target\(name: "Libluajit"[^)]*\)\)', "", mpvkit)
ffmpeg = block("_FFmpeg")

commit = next(
    l.split("=", 1)[1].strip()
    for l in (module / "upstream.env").read_text().splitlines()
    if l.startswith("UPSTREAM_COMMIT=")
)
package = f'''// swift-tools-version:5.9
// VYGENEROVÁNO workflow „Build MPVKit“ (Modules/MPVKit/scripts/render-package.py) – needitovat ručně.
// libmpv a FFmpeg zkompilované z edde746/mpv-build {commit[:12]} (+ patche Modules/MPVKit/patches),
// ostatní knihovny převzaté z jeho vydání; všechno leží ve vydání {base_url.rsplit("/", 1)[-1]} repa Fuze.

import PackageDescription

let package = Package(
    name: "MPVKit",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "MPVKit-GPL", targets: ["MPVKit"]),
    ],
    targets: [
        {mpvkit},
        {ffmpeg},

{chr(10).join(lines)}
    ]
)
'''
(module / "Package.swift").write_text(package)

# Licence všech knihoven (balík je přibalí do appky) a prázdný C target _FFmpeg.
for src, dst in (("Sources/_MPVKit/licenses", "Sources/MPVKit/licenses"), ("Sources/_FFmpeg", "Sources/_FFmpeg")):
    shutil.rmtree(module / dst, ignore_errors=True)
    shutil.copytree(upstream / src, module / dst)
(module / "Sources/MPVKit/MPVKit.swift").write_text(
    "// Prázdný modul: přes něj appka linkuje libmpv, FFmpeg a ostatní knihovny (import MPVKit, Libmpv, Libav…).\n"
)
shutil.copyfile(upstream / "LICENSE", module / "LICENSE")
print("Package.swift hotový")
