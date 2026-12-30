#!/bin/bash
# Build the shared desktop app on this Mac or check the capture bridge
# with generated audio only. Neither mode installs or launches Pipit.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
case "$*" in
    "") mode=app ;;
    --test) mode='test' ;;
    *) echo "Usage: Desktop/build-mac.sh [--test]" >&2; exit 2 ;;
esac

case "$(uname -m)" in
    arm64) rid=osx-arm64 ;;
    x86_64) rid=osx-x64 ;;
    *) echo "Build on an Apple silicon or Intel Mac." >&2; exit 1 ;;
esac
if [[ -n "${DOTNET_ROOT:-}" ]]; then
    dotnet="$DOTNET_ROOT/dotnet"
elif [[ -x "$root/.build/dotnet/dotnet" ]]; then
    dotnet="$root/.build/dotnet/dotnet"
else
    dotnet="$(command -v dotnet || true)"
fi
if [[ ! -x "$dotnet" ]]; then
    echo "Install the .NET 10 SDK or point DOTNET_ROOT at its folder." >&2
    exit 1
fi

export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
capture=Desktop/Pipit.Capture/Mac
out="$root/.build/desktop/mac"
mkdir -p "$out"
build="$(mktemp -d "$out/.build-XXXXXXXX")"
trap 'rm -rf "$build"' EXIT
log="$out/build-$mode.log"
run() {
    if ! "$@" >>"$log" 2>&1; then
        tail -24 "$log" >&2
        echo "Full build log: $log" >&2
        exit 1
    fi
}
: >"$log"

# Only the existing Swift capture sources are linked. No model, driver,
# SwiftPM plugin or second recorder runs alongside the desktop app.
echo "Building Pipit's microphone and system audio bridge…"
swift=(xcrun swiftc -target "$(uname -m)-apple-macosx15.0" -swift-version 6
    -parse-as-library -warnings-as-errors -whole-module-optimization)
run "${swift[@]}" -module-name PipitCore -emit-module -emit-module-path "$build/PipitCore.swiftmodule" \
    -emit-object -o "$build/PipitCore.o" Sources/PipitCore/*/*.swift
sources=(Sources/PipitAudio/{AudioBufferPacket,BoundedWork,BufferLevel,CaptureFormat,CoreAudioProcesses}.swift
    Sources/PipitAudio/{LiveTrackResampler,LockedBox,MicrophoneSource,RemoteAudioSource,TrackAudioStream}.swift
    "$capture/CaptureBridge.swift")
if [[ "$mode" == test ]]; then
    sources+=(Desktop/Pipit.Capture.Tests/SyntheticAudio.swift)
    destination="$build/test"
    run "$dotnet" build Desktop/Pipit.Capture.Tests --disable-build-servers -m:1 -o "$destination"
else
    bundle="$build/Pipit Desktop.app"
    destination="$bundle/Contents/MacOS"
    mkdir -p "$bundle/Contents/Resources" "$destination"
    echo "Publishing Pipit Desktop for ${rid}…"
    run "$dotnet" publish Desktop/Pipit.Desktop --disable-build-servers -c Release -r "$rid" \
        --self-contained true -m:1 -p:DebugType=None -p:DebugSymbols=false -o "$destination"
    run bash Desktop/copy-runtime-notices.sh "$dotnet" "$destination"
fi
run "${swift[@]}" -O -emit-library -module-name PipitMacCapture -I "$build" "$build/PipitCore.o" \
    -Xlinker -dead_strip -Xlinker -install_name -Xlinker @rpath/libPipitMacCapture.dylib \
    "${sources[@]}" -o "$destination/libPipitMacCapture.dylib"

if [[ "$mode" == test ]]; then
    run xcrun swiftc -target "$(uname -m)-apple-macosx15.0" -I "$build" "$build/PipitCore.o" \
        Desktop/Pipit.Archive.Tests/ArchiveInterop.swift -o "$build/archive-interop"
    run "$dotnet" build Desktop/Pipit.Archive.Tests --disable-build-servers -m:1 -o "$build/archive"
    run "$dotnet" "$build/archive/Pipit.Archive.Tests.dll" --swift-reader "$build/archive-interop"
    run "$dotnet" "$destination/Pipit.Capture.Tests.dll"
    run "$dotnet" "$destination/Pipit.Capture.Tests.dll" --mac-bridge
    tail -5 "$log"
    exit 0
fi

info="$bundle/Contents/Info.plist"
cp "$capture/Info.plist" "$info"
cp Assets/Pipit/AppIcons/Pipit.icns "$bundle/Contents/Resources/"
run plutil -replace CFBundleShortVersionString -string "$(cat VERSION)" "$info"
run plutil -lint "$info"
run codesign --force --deep --sign - "$bundle"
run codesign --verify --deep --strict "$bundle"
target="$out/Pipit Desktop.app"
if [[ -e "$target" || -L "$target" ]]; then
    if [[ -L "$target" || "$(plutil -extract CFBundleIdentifier raw "$target/Contents/Info.plist")" != com.pipit.desktop ]]; then
        echo "Move the existing item at $target before building Pipit Desktop." >&2
        exit 1
    fi
    mv "$target" "$build/previous.app"
fi
if ! mv "$bundle" "$target"; then
    if [[ -d "$build/previous.app" ]]; then mv "$build/previous.app" "$target"; fi
    exit 1
fi
echo "Built a locally signed app at $target"
for tool in ffmpeg ffplay; do
    if ! PATH="$(plutil -extract LSEnvironment.PATH raw "$target/Contents/Info.plist")" command -v "$tool" >/dev/null; then
        echo "$tool is missing. Install FFmpeg with ffplay for audio processing and playback." >&2
    fi
done
