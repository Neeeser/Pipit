#!/bin/bash
# Run from any directory. Publishing a Linux package never installs a launcher,
# changes audio routes or registers the browser extension on the build host.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
rid="${1:-linux-x64}"
if [[ $# -gt 1 || ( "$rid" != linux-x64 && "$rid" != linux-arm64 ) ]]; then
    echo "Usage: Desktop/build-linux.sh [linux-x64|linux-arm64]" >&2
    exit 2
fi
if [[ -n "${DOTNET_ROOT:-}" ]]; then
    dotnet="$DOTNET_ROOT/dotnet"
elif [[ -x "$root/.build/dotnet/dotnet" ]]; then
    dotnet="$root/.build/dotnet/dotnet"
else
    dotnet="$(command -v dotnet || true)"
fi
if [[ ! -x "$dotnet" ]] || ! command -v node >/dev/null || ! command -v python3 >/dev/null; then
    echo "Building Pipit needs the .NET 10 SDK, Node.js and Python 3. Set DOTNET_ROOT if dotnet isn’t on PATH." >&2
    exit 1
fi

export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 COPYFILE_DISABLE=1
out="$root/.build/desktop/$rid"
mkdir -p "$out"
stage="$(mktemp -d "$out/.build-XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
package="$stage/Pipit"
log="$out/build.log"
run() {
    if ! "$@" >>"$log" 2>&1; then
        tail -24 "$log" >&2
        echo "Full build log: $log" >&2
        exit 1
    fi
}
: >"$log"
echo "Building the Pipit browser extension…"
run bash extension/build.sh
publish() {
    run "$dotnet" publish "$1" --disable-build-servers -c Release -r "$rid" \
        --self-contained true -m:1 -p:DebugType=None -p:DebugSymbols=false -o "$2"
}
echo "Publishing Pipit Desktop and the command-line tool for ${rid}…"
publish Desktop/Pipit.Desktop "$package"
publish Desktop/Pipit.CommandLine "$package/cli"
run bash Desktop/copy-runtime-notices.sh "$dotnet" "$package"
cp Assets/Pipit/AppIcons/Pipit.iconset/icon_512x512.png "$package/Pipit.png"
cp Desktop/Linux.md Desktop/Linux/{check,make-launcher}.sh "$package/"
chmod +x "$package"/{Pipit,cli/pipit,check.sh,make-launcher.sh}

for file in Pipit cli/pipit libcoreclr.so cli/libcoreclr.so libSkiaSharp.so libHarfBuzzSharp.so \
    EchoModels/dtln-aec-512.weights EchoModels/dtln-aec-512.json EchoModels/localvqe-v1.4-aec-2.7K-f32.gguf \
    libsherpa-onnx-c-api.so libonnxruntime.so DesktopNotices.txt ModelNotices.txt LICENSE.txt cli/LICENSE.txt \
    DotNet-LICENSE.txt DotNet-THIRD-PARTY-NOTICES.txt cli/DotNet-LICENSE.txt cli/DotNet-THIRD-PARTY-NOTICES.txt \
    browser/Chrome/manifest.json browser/Chrome/shared/{provider,content,background}.js; do
    if [[ ! -s "$package/$file" ]]; then
        echo "Missing $file in the Linux package. See $log." >&2
        exit 1
    fi
done
# Standard tar headers keep Mac file provenance and the build account out
# of the package, and extract without warnings under GNU tar.
headers=(--format=ustar)
if [[ "$(tar --version)" == bsdtar* ]]; then
    headers+=(--no-xattrs --no-acls --no-fflags --uid 0 --gid 0 --uname root --gname root)
    if [[ "$(uname -s)" == Darwin ]]; then headers+=(--no-mac-metadata); fi
else
    headers+=(--owner=0 --group=0 --numeric-owner)
fi
run tar -czf "$stage/Pipit-$rid.tar.gz" "${headers[@]}" -C "$stage" Pipit
run tar -tzf "$stage/Pipit-$rid.tar.gz"
run python3 - "$stage/Pipit-$rid.tar.gz" <<'PY'
from hashlib import sha256
from pathlib import Path
import sys

package = Path(sys.argv[1])
digest = sha256()
with package.open("rb") as source:
    for chunk in iter(lambda: source.read(1024 * 1024), b""):
        digest.update(chunk)
package.with_suffix(".gz.sha256").write_text(f"{digest.hexdigest()}  {package.name}\n", encoding="ascii")
PY
target="$out/Pipit"
if [[ -e "$target" || -L "$target" ]]; then
    if [[ -L "$target" || ! -f "$target/Pipit.dll" || ! -f "$target/cli/pipit.dll" ]]; then
        echo "Move the existing item at $target before building Pipit." >&2
        exit 1
    fi
    mv "$target" "$stage/previous"
fi
if ! mv "$package" "$target"; then
    if [[ -d "$stage/previous" ]]; then mv "$stage/previous" "$target"; fi
    exit 1
fi
mv "$stage/Pipit-$rid.tar.gz" "$stage/Pipit-$rid.tar.gz.sha256" "$out/"
echo "Built $out/Pipit-$rid.tar.gz"
echo "On Linux, extract the archive and run ./check.sh inside the Pipit folder."
