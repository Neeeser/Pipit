#!/bin/bash
# Locate a resource folder in a SwiftPM resource bundle. Native builds use a
# flat bundle; SwiftBuild uses the macOS Contents/Resources layout.
# Usage: scripts/bundle-resource-path.sh BUNDLE FOLDER
set -euo pipefail
bundle="$1"
folder="$2"
for path in "$bundle/$folder" "$bundle/Contents/Resources/$folder"; do
    if [ -d "$path" ]; then
        printf '%s\n' "$path"
        exit 0
    fi
done
echo "no $folder in $bundle. Build first." >&2
exit 1
