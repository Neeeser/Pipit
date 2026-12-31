#!/bin/bash
# From the repository root, run this script in the echo benchmark's Python environment.
set -euo pipefail
root="$(pwd)"
mkdir -p "$root/.build"
target=$(mktemp -d "$root/.build/aec3.XXXXXXXX")
ref=aa42831d4bf0768ced525d89783944a08251a92d
mkdir -p "$target/Sources/Reference"
git archive "$ref" Sources/CWebRTCAEC3 Sources/PipitCore Sources/PipitAudio | tar -xf - -C "$target"
for type in TimelineTrackReader EchoCancellationPass; do
  git show "$ref:Sources/PipitServices/$type.swift" > "$target/Sources/Reference/$type.swift"
done
# Copy the three target definitions from this exact revision.
git show "$ref:Package.swift" > "$target/original.txt"
{
  head -n 2 "$target/original.txt"
  echo 'let package = Package(name: "Reference", platforms: [.macOS(.v15)], targets: ['
  sed -n '36p;49,68p' "$target/original.txt"
  echo '.executableTarget(name: "Reference", dependencies: ["PipitCore", "PipitAudio"])], cxxLanguageStandard: .cxx17)'
} > "$target/Package.swift"
cat > "$target/Sources/Reference/main.swift" <<'SWIFT'
import AVFoundation
import PipitAudio
import PipitCore

func track(_ path: String, _ kind: CaptureTrack) throws -> TrackAudioLocation {
    let url = URL(fileURLWithPath: path)
    let file = try AVAudioFile(forReading: url)
    precondition(file.fileFormat.sampleRate == 16000 && file.fileFormat.channelCount == 1)
    let info = AudioArchive.Track(
        file: url.lastPathComponent, sampleRate: 16000, channelCount: 1,
        frameCount: file.length, seconds: Double(file.length) / 16000, firstFrameHostTime: nil)
    return .archived(track: kind, record: info, directory: url.deletingLastPathComponent(), compactedAt: Date())
}

let args = CommandLine.arguments
let mic = try track(args[1], .mic)
let ref = try track(args[2], .remote)
let timing = try EchoCancellationPass.measureAlignment(microphone: mic, reference: ref, timelineOffset: 0)
let offset = timing.isUsable ? timing.offsetSeconds : 0
var samples = [Float]()
_ = try EchoCancellationPass.run(microphone: mic, reference: ref, referenceOffset: offset) { samples.append(contentsOf: $0) }
try samples.withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath: args[3])) }
SWIFT
cd "$target"
"$root/scripts/build.sh" release --package-path "$target" --product Reference -j 4

cd "$root"
export AEC3_REFERENCE="$target/.build/release/Reference"
PYTHONPATH=Benchmarks/aec python - "$@" <<'PYTHON'
import os
from pathlib import Path
import subprocess
import numpy as np
import harness


def reference(mic: Path, ref: Path, out: Path) -> None:
    binary = Path(os.environ["AEC3_REFERENCE"])
    raw = out.with_suffix(".f32")
    try:
        subprocess.run([binary, mic, ref, raw], check=True, capture_output=True)
        samples = np.fromfile(raw, dtype="<f4")
        if samples.size != harness.sf.info(mic).frames:
            raise ValueError(f"Unexpected output length for {out.stem}")
        harness.cand.write(out, samples)
    finally:
        raw.unlink(missing_ok=True)


harness.cand.all_candidates = lambda: {"webrtc-aec3": reference}
raise SystemExit(harness.main())

PYTHON
