#!/bin/bash
# Bind the launcher to the final location after the user extracts the app.
set -euo pipefail
cd "$(dirname "$0")"
folder="$(pwd -P)"
if [[ ! -x "$folder/Pipit" || ! -s "$folder/Pipit.png" ]]; then
    echo "Extract the whole Pipit folder before creating the launcher." >&2
    exit 1
fi
if [[ "$folder" == *$'\n'* || "$folder" == *$'\r'* ]]; then
    echo "Move Pipit to a folder with a single-line path, then try again." >&2
    exit 1
fi
# Desktop entry values are unescaped once, then Exec is unquoted again.
# A literal percent in an Exec field is written twice.
executable="$(printf '%s' "$folder/Pipit" | sed 's/[\\"$`]/\\&/g; s/\\/\\\\/g; s/%/%%/g')"
icon="$(printf '%s' "$folder/Pipit.png" | sed 's/\\/\\\\/g')"
temporary="$(mktemp "$folder/.pipit-XXXXXXXX")"
trap 'rm -f "$temporary"' EXIT
cat >"$temporary" <<ENTRY
[Desktop Entry]
Type=Application
Name=Pipit
Comment=Record and transcribe meetings
Exec="$executable"
Icon=$icon
Terminal=false
Categories=AudioVideo;Audio;Office;
ENTRY
chmod u+x "$temporary"
mv "$temporary" "$folder/Pipit.desktop"
echo "Created $folder/Pipit.desktop"
