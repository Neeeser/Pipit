#!/usr/bin/env python3
"""Collect the desktop libraries' license files next to Pipit."""
from hashlib import sha256
import json
from pathlib import Path
import sys
from urllib.request import urlopen

# These packages declare the license in NuGet but omit the full text.
# Keep these files pinned when updating a desktop dependency.
SOURCES = (
    ("Avalonia", "AvaloniaUI/Avalonia/33b76110c35c1e5843fecb309f56f995bd4b0c14/licence.md",
     "213814d306090074d234d760239ff0f67eb9b8d20eefb4d5631bb39dbe0b769b"),
    ("NAudio", "naudio/NAudio/012a90bab78724d0ba0c02c65f7cec107218fdde/LICENSE",
     "e518e168af44d37da3de236e719c986169e47b46b90e37c1355056175744e037"),
    ("Tmds.DBus", "tmds/Tmds.DBus/8cb04f66c330b64244e996ff68f685f27f7381a0/COPYING",
     "aca3b49277abcc7886ccb2f115603a9f5b15fc3f96019a10c00f2974098b210c"),
    ("MicroCom", "kekekeks/MicroCom/cd2fa3c89525fbe7b46bd13f9ec8c77bd829e815/LICENSE",
     "6ee769c9ac4dac9abb16b98b1341e9528ff9f4ab685481410d3376d14148f3a9"),
    ("inter", "rsms/inter/353b61b9f4430d5f420d56605a6e7993e0941470/LICENSE.txt",
     "262481e844521b326f5ecd053e59b98c8b2da78c8ee1bdbb6e8174305e54935a"),
)


def license_text(cache: Path, name: str, path: str, digest: str) -> str:
    local = cache / f"{name}.txt"
    data = local.read_bytes() if local.is_file() else b""
    url = "https://raw.githubusercontent.com/" + path
    if sha256(data).hexdigest() != digest:
        with urlopen(url, timeout=30) as response:
            data = response.read(65536)
        if sha256(data).hexdigest() != digest:
            raise SystemExit(f"The license for {name} has changed. Check the source at {url}.")
        local.write_bytes(data)
    return f"{name}\n{url}\n\n{data.decode('utf-8-sig').strip()}"


def collect(packages: Path, app: Path) -> None:
    cache = Path(__file__).resolve().parents[1] / ".build" / "desktop" / "notices"
    cache.mkdir(parents=True, exist_ok=True)
    notices = [license_text(cache, *entry) for entry in SOURCES]
    libraries = json.loads((app / "Pipit.deps.json").read_text(encoding="utf-8-sig"))["libraries"]
    included = set()
    for dependency in libraries:
        name, version = dependency.split("/", 1)
        if name not in {"SkiaSharp", "HarfBuzzSharp", "System.Numerics.Tensors", "System.Security.Cryptography.ProtectedData"}:
            continue
        folder = packages / name.lower() / version
        for file in sorted(folder.iterdir()):
            if file.name.lower() not in ("license.txt", "third-party-notices.txt"):
                continue
            body = file.read_text(encoding="utf-8-sig").strip()
            if body not in included:
                included.add(body)
                notices.append(f"{name} {version} · {file.name}\n\n{body}")
    (app / "DesktopNotices.txt").write_text("\n\n\n".join(notices) + "\n", encoding="utf-8")


if __name__ == "__main__":
    collect(Path(sys.argv[1]), Path(sys.argv[2]))
