#!/bin/bash
# A self-contained publish bundles .NET. Ship the notices from the same
# runtime pack, including the separate runtime in the command-line folder.
set -euo pipefail
if [[ $# -ne 2 ]]; then
    echo "Usage: Desktop/copy-runtime-notices.sh DOTNET PUBLISH_DIRECTORY" >&2
    exit 2
fi
root="$(cd "$(dirname "$0")/.." && pwd)"
packages="$("$1" msbuild "$root/Desktop/Pipit.CommandLine/Pipit.CommandLine.csproj" -nologo -getProperty:NuGetPackageRoot)"
copy_notices() {
    local destination="$1" pack source
    pack="$(sed -nE 's#^[[:space:]]*"runtimepack\.Microsoft\.NETCore\.App\.Runtime\.([a-z0-9-]+)/([0-9]+\.[0-9]+\.[0-9]+)".*#\1/\2#p' "$1/$2.deps.json" | sort -u)"
    if [[ ! "$pack" =~ ^[a-z0-9-]+/[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "Could not identify the .NET runtime in $2.deps.json." >&2
        exit 1
    fi
    source="$packages/microsoft.netcore.app.runtime.$pack"
    cp "$source/LICENSE.TXT" "$destination/DotNet-LICENSE.txt"
    cp "$source/THIRD-PARTY-NOTICES.TXT" "$destination/DotNet-THIRD-PARTY-NOTICES.txt"
}
copy_notices "$2" Pipit
if [[ -d "$2/cli" ]]; then copy_notices "$2/cli" pipit; fi
python3 "$root/Desktop/collect-notices.py" "$packages" "$2"
