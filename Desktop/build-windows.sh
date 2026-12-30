#!/bin/bash
# Build a portable Windows ZIP on macOS or Linux. Nothing is installed.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
if [[ $# -ne 0 ]]; then
    echo "Usage: Desktop/build-windows.sh" >&2
    exit 2
fi

if [[ -n "${DOTNET_ROOT:-}" ]]; then
    dotnet="$DOTNET_ROOT/dotnet"
elif [[ -x "$root/.build/dotnet/dotnet" ]]; then
    dotnet="$root/.build/dotnet/dotnet"
else
    dotnet="$(command -v dotnet || true)"
fi
if [[ ! -x "$dotnet" ]]; then
    echo "Install the .NET 10 SDK or set DOTNET_ROOT to its folder." >&2
    exit 1
fi
for program in node python3; do
    if ! command -v "$program" >/dev/null; then
        echo "Install $program to build the Windows package." >&2
        exit 1
    fi
done

export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
out="$root/.build/desktop/windows"
mkdir -p "$out"
stage="$(mktemp -d "$out/.stage-XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/Pipit"
log="$out/build.log"
: >"$log"
run() {
    if ! "$@" >>"$log" 2>&1; then
        tail -24 "$log" >&2
        echo "See the full log at $log" >&2
        exit 1
    fi
}

echo "Building the browser extension…"
run ./extension/build.sh
version="$("$dotnet" msbuild Desktop/Pipit.Desktop/Pipit.Desktop.csproj -nologo -getProperty:Version)"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+.][0-9A-Za-z.-]+)?$ ]]; then
    echo "Check VERSION and Desktop/Directory.Build.props." >&2
    exit 1
fi
archive="Pipit-$version-win-x64.zip"
publish=("$dotnet" publish --disable-build-servers -c Release -r win-x64 --self-contained true -m:1
    -p:DebugType=None -p:DebugSymbols=false "-p:Version=$version")
echo "Publishing Pipit $version for Windows x64…"
run "${publish[@]}" Desktop/Pipit.Desktop -o "$app"
run "${publish[@]}" Desktop/Pipit.CommandLine -o "$app/cli"
run bash Desktop/copy-runtime-notices.sh "$dotnet" "$app"
cp Desktop/{Install,Uninstall,WindowsPackage}.ps1 "Desktop/Start Here.txt" "$app/"

echo "Checking files and writing the portable ZIP…"
run python3 - "$app" "$version" "$stage/$archive" <<'PY'
import hashlib
import json
import struct
import sys
import zipfile
from pathlib import Path

folder = Path(sys.argv[1])
archive = Path(sys.argv[3])
required = {
    "Pipit.exe", "Pipit.dll", "coreclr.dll", "Pipit.Archive.dll", "Pipit.Capture.dll",
    "Pipit.Engine.dll", "Pipit.Speech.dll", "Pipit.CloudSpeech.dll", "NAudio.Wasapi.dll", "Avalonia.Win32.dll",
    "libSkiaSharp.dll", "libHarfBuzzSharp.dll", "System.Security.Cryptography.ProtectedData.dll",
    "cli/pipit.exe", "cli/pipit.dll", "cli/coreclr.dll", "cli/Pipit.Archive.dll",
    "browser/Chrome/manifest.json", "browser/Chrome/shared/background.js", "browser/Chrome/shared/content.js",
    "browser/Chrome/shared/provider.js", "EchoModels/dtln-aec-512.weights", "EchoModels/dtln-aec-512.json",
    "EchoModels/localvqe-v1.4-aec-2.7K-f32.gguf", "ModelNotices.txt", "LICENSE.txt", "cli/LICENSE.txt",
    "DesktopNotices.txt", "SpeechNotices.md", "ONNXRuntime-ThirdPartyNotices.txt", "onnxruntime.dll", "sherpa-onnx-c-api.dll",
    "DotNet-LICENSE.txt", "DotNet-THIRD-PARTY-NOTICES.txt", "cli/DotNet-LICENSE.txt",
    "cli/DotNet-THIRD-PARTY-NOTICES.txt", "Install.ps1", "Uninstall.ps1", "WindowsPackage.ps1", "Start Here.txt"
}

def digest(path: Path) -> str:
    checksum = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            checksum.update(chunk)
    return checksum.hexdigest()

def check_windows_binary(file: Path, subsystem: int) -> None:
    # The desktop must launch without a console. The CLI needs its caller's console.
    with file.open("rb") as binary:
        if binary.read(2) != b"MZ":
            raise SystemExit(f"{file.name} is not a Windows executable")
        binary.seek(60)
        header = struct.unpack("<I", binary.read(4))[0]
        binary.seek(header)
        if binary.read(6) != b"PE\x00\x00\x64\x86":
            raise SystemExit(f"{file.name} is not a Windows x64 executable")
        binary.seek(header + 24 + 68)
        if struct.unpack("<H", binary.read(2))[0] != subsystem:
            raise SystemExit(f"{file.name} has the wrong Windows subsystem")

files = {}
seen = set()
for item in sorted(folder.rglob("*")):
    name = item.relative_to(folder).as_posix()
    if item.is_symlink() or name.casefold() in seen:
        raise SystemExit(f"Unexpected link or duplicate Windows path at {name}")
    seen.add(name.casefold())
    if item.is_file():
        if item.suffix.lower() in {".pdb", ".wav", ".m4a", ".partial", ".log"}:
            raise SystemExit(f"Unexpected file in the release directory at {name}")
        files[name] = digest(item)
for name in sorted(required):
    if name not in files or (folder / name).stat().st_size == 0:
        raise SystemExit(f"The Windows package is missing {name}")
check_windows_binary(folder / "Pipit.exe", 2)
check_windows_binary(folder / "cli/pipit.exe", 3)
manifest = folder / "pipit-package.json"
manifest.write_text(json.dumps({
    "product": "Pipit", "schema": 1, "version": sys.argv[2],
    "files": [{"name": name, "sha256": checksum} for name, checksum in files.items()]
}, indent=2) + "\n", encoding="utf-8")
with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_DEFLATED) as package:
    for name in [*files, manifest.name]:
        package.write(folder / name, "Pipit/" + name)
with zipfile.ZipFile(archive) as package:
    if package.testzip() is not None:
        raise SystemExit("The ZIP failed verification.")
archive.with_suffix(".zip.sha256").write_text(f"{digest(archive)}  {archive.name}\n", encoding="ascii")
print(f"Verified {len(files)} files. ZIP size is {archive.stat().st_size} bytes.")
PY
mv "$stage/$archive" "$stage/$archive.sha256" "$out/"
tail -1 "$log"
echo "Built $out/$archive"
