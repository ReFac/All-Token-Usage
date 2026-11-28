#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
if [[ "$(uname -m)" != arm64 ]]; then
    echo 'Build the macOS editions on Apple silicon.' >&2
    exit 1
fi

swift build --configuration release --arch arm64
products="$(swift build --configuration release --arch arm64 --show-bin-path)"
output="$PWD/dist"
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT
mkdir -p "$output" "$staging/AppIcon.iconset"

app="$staging/CLIs Token Usage.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$staging/Terminal"
cp Packaging/Info.plist "$app/Contents/Info.plist"
install -m 755 "$products/TokenUsage" "$app/Contents/MacOS/TokenUsage"
install -m 755 "$products/token-usage" "$app/Contents/Resources/token-usage"
swift Scripts/make-icon.swift "$staging/AppIcon.iconset"
cp Sources/CZstd/LICENSE "$app/Contents/Resources/Zstandard-LICENSE"
cp Sources/CZstd/LICENSE "$staging/Terminal/Zstandard-LICENSE"
iconutil --convert icns "$staging/AppIcon.iconset" --output "$app/Contents/Resources/AppIcon.icns"

if [[ -n "${SIGNING_IDENTITY:-}" ]]; then
    codesign --force --timestamp --options runtime --sign "$SIGNING_IDENTITY" "$app/Contents/Resources/token-usage"
    codesign --force --timestamp --options runtime --sign "$SIGNING_IDENTITY" "$app"
else
    codesign --force --sign - "$app/Contents/Resources/token-usage"
    codesign --force --sign - "$app"
fi
codesign --verify --deep --strict "$app"
ditto -c -k --keepParent "$app" "$staging/Clis-Token-Usage-macOS-arm64.zip"
cp "$app/Contents/Resources/token-usage" "$staging/Terminal/token-usage"
ditto -c -k "$staging/Terminal" "$staging/Clis-Token-Usage-terminal-macOS-arm64.zip"
mkdir "$staging/Clis-Token-Usage-server"
cp remote/token_usage_agent.py remote/install.sh remote/install.ps1 "$staging/Clis-Token-Usage-server/"
if [[ -f remote/README.md ]]; then cp remote/README.md "$staging/Clis-Token-Usage-server/"; fi
ditto -c -k --keepParent "$staging/Clis-Token-Usage-server" "$staging/Clis-Token-Usage-server.zip"

release_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Packaging/Info.plist)"
tag="v$release_version"
test "$(CFFIXED_USER_HOME="$staging" "$products/token-usage" --version)" = "token-usage $release_version"
repo="${GITHUB_REPOSITORY:-ReFac/Clis-Token-Usage}"
cat > "$staging/update.json" <<MANIFEST
{
  "version": "$release_version",
  "url": "https://github.com/$repo/releases/tag/$tag"
}
MANIFEST
for asset in Clis-Token-Usage-macOS-arm64.zip Clis-Token-Usage-terminal-macOS-arm64.zip Clis-Token-Usage-server.zip update.json; do
    mv -f "$staging/$asset" "$output/$asset"
done
(
    cd "$output"
    shasum -a 256 Clis-Token-Usage-*.zip update.json > SHA256SUMS.txt
)
printf '%s\n' "$output"
