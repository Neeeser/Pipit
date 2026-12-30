#!/bin/bash
# Test the desktop app with generated audio and a temporary meetings folder.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -n "${DOTNET_ROOT:-}" ]]; then
    dotnet="$DOTNET_ROOT/dotnet"
elif [[ -x .build/dotnet/dotnet ]]; then
    dotnet="$PWD/.build/dotnet/dotnet"
else
    dotnet="$(command -v dotnet || true)"
fi
if [[ ! -x "$dotnet" ]]; then
    echo "Install the .NET 10 SDK or set DOTNET_ROOT to its folder." >&2
    exit 1
fi
for option in "$@"; do
    case "$option" in
        --native-ui|--screenshots|--software-rendering) ;;
        *) echo "Usage: Desktop/test.sh [--native-ui] [--screenshots] [--software-rendering]" >&2; exit 2 ;;
    esac
done
case "$(uname -s)" in
    MINGW*|MSYS*) ;;
    *) if ! command -v ffmpeg >/dev/null; then
        echo "Install FFmpeg to test audio import, playback files and trimming." >&2
        exit 1
    fi ;;
esac
export DOTNET_NOLOGO=1 DOTNET_CLI_TELEMETRY_OPTOUT=1
directory="$PWD/.build/desktop-tests"
mkdir -p "$directory"
check() {
    local name="$1"
    shift
    local project="Desktop/Pipit.$name.Tests"
    local log="$directory/$name.log"
    echo "Checking ${name}…"
    if ! "$dotnet" build "$project" --disable-build-servers -c Release -m:1 >"$log" 2>&1 ||
        ! "$dotnet" "$project/bin/Release/net10.0/Pipit.$name.Tests.dll" "$@" >>"$log" 2>&1; then
        tail -32 "$log" >&2
        echo "See $log for the full output." >&2
        exit 1
    fi
    tail -1 "$log"
}
for suite in Archive Capture Speech CloudSpeech CommandLine; do
    check "$suite"
done
check Desktop "$@"
echo "All six desktop suites passed. Logs are in $directory."
