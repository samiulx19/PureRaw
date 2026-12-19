#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 2 ]]; then
    echo "Usage: package-ipa.sh path/to/PureRAW.app path/to/output.ipa" >&2
    exit 2
fi
app=$1
ipa=$2
[[ -d "$app" && ! -e "$ipa" ]]
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
bundle="$stage/Payload/PureRAW.app"
mkdir -p "$stage/Payload" "$(dirname "$ipa")"
ditto --norsrc --noextattr "$app" "$bundle"

# Some linkers emit an ad-hoc signature. Keep the distributed copy unsigned.
if codesign -d "$bundle" 2>/dev/null; then
    codesign --remove-signature "$bundle"
fi
ditto -c -k --norsrc --noextattr --keepParent "$stage/Payload" "$ipa"

# Inspect what will actually be uploaded, including the device platform in the Mach-O.
unzip -tq "$ipa"
unzip -q "$ipa" -d "$stage/inspect"
verified="$stage/inspect/Payload/PureRAW.app"
for look in Natural Authentic Cinema; do
    cmp "Core/G4Assets/$look.g4lut" "$verified/$look.g4lut"
    cmp "Core/G4Assets/$look.g4ref" "$verified/$look.g4ref"
done
for asset in Core/G5Assets/*.g5lut; do
    cmp "$asset" "$verified/$(basename "$asset")"
done
info="$verified/Info.plist"
binary="$verified/PureRAW"
plutil -lint "$info"
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleExecutable' "$info")" == PureRAW ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleSupportedPlatforms:0' "$info")" == iPhoneOS ]]
[[ -x "$binary" && "$(xcrun lipo -archs "$binary")" == arm64 ]]
load_commands=$(xcrun vtool -show-build "$binary")
grep -Eq 'platform[[:space:]]+IOS[[:space:]]*$' <<< "$load_commands"
[[ ! -e "$verified/embedded.mobileprovision" && ! -e "$verified/_CodeSignature" ]]
if codesign -d "$binary" 2>/dev/null; then
    echo "The packaged executable still has a signature." >&2
    exit 1
fi
