#!/bin/bash
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "Usage: bash scripts/package-dmg.sh <R2 Mountain.app> <output.dmg>" >&2
  exit 2
fi

app=$1
output=$2
extension="$app/Contents/PlugIns/R2MountainFileProvider.appex"
/usr/bin/lipo "$app/Contents/MacOS/R2 Mountain" -verify_arch arm64 x86_64
/usr/bin/lipo "$extension/Contents/MacOS/R2MountainFileProvider" -verify_arch arm64 x86_64

output_dir="$(dirname "$output")"
mkdir -p "$output_dir"
work="$(mktemp -d "$output_dir/.package-dmg.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT

mkdir "$work/stage"
ditto "$app" "$work/stage/R2 Mountain.app"
ln -s /Applications "$work/stage/Applications"
hdiutil create -srcfolder "$work/stage" -volname 'R2 Mountain' -format UDZO "$work/R2-Mountain.dmg"
hdiutil verify "$work/R2-Mountain.dmg"
mv -f "$work/R2-Mountain.dmg" "$output"
