#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
if [[ "$(uname -m)" != arm64 ]]; then
    echo 'Build the macOS editions on Apple silicon.' >&2
    exit 1
fi

release_key="${RELEASE_SIGNING_KEY_PATH:-$HOME/Library/Application Support/Clis-Token-Usage Release Signing/ed25519.key}"
if [[ "$release_key" == '~/'* ]]; then
    release_key="$HOME/${release_key:2}"
fi
export RELEASE_SIGNING_KEY_PATH="$release_key"
if [[ -e "$release_key" || -L "$release_key" ]]; then
    expected_signing_key="$(sed -nE 's/.*(^|[[:space:]])signingPublicKey([[:space:]]*:[[:space:]]*String)?[[:space:]]*=[[:space:]]*"([A-Za-z0-9+\/=]+)".*/\3/p' Sources/UsageCore/GitHubUpdates.swift)"
    if [[ -z "$expected_signing_key" ]]; then
        echo 'The app source does not declare a release signing public key.' >&2
        exit 1
    fi
    actual_signing_key="$(swift Scripts/sign-release.swift public-key)"
    if [[ "$actual_signing_key" != "$expected_signing_key" ]]; then
        echo 'The release key does not match the public key in the app source.' >&2
        exit 1
    fi
elif [[ "${RELEASE_REQUIRE_SIGNATURE:-0}" == 1 ]]; then
    echo 'A release signature is required. Create or restore the private key before packaging.' >&2
    exit 1
fi

swift build --configuration release --arch arm64
products="$(swift build --configuration release --arch arm64 --show-bin-path)"
output="$PWD/dist"
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT
mkdir -p "$output" "$staging/AppIcon.iconset"

app="$staging/CLIs Token Usage.app"
artwork_bundle="$app/Contents/Resources/CLIsTokenUsage_UsageApp.bundle"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/RemoteAgent" "$staging/Terminal/RemoteAgent"
remote_payload=(remote/token_usage.py remote/token_usage_agent.py remote/portable_accounts.py remote/portable_profiles.py)
cp "${remote_payload[@]}" "$app/Contents/Resources/RemoteAgent/"
cp "${remote_payload[@]}" "$staging/Terminal/RemoteAgent/"
cp Packaging/Info.plist "$app/Contents/Info.plist"
cp -R "$products/CLIsTokenUsage_UsageApp.bundle" "$artwork_bundle"
install -m 755 "$products/TokenUsage" "$app/Contents/MacOS/TokenUsage"
install -m 755 "$products/token-usage" "$app/Contents/Resources/token-usage"
swift Scripts/make-icon.swift "$staging/AppIcon.iconset"
cp Sources/CZstd/LICENSE "$app/Contents/Resources/Zstandard-LICENSE"
cp Sources/CZstd/LICENSE "$staging/Terminal/Zstandard-LICENSE"
iconutil --convert icns "$staging/AppIcon.iconset" --output "$app/Contents/Resources/AppIcon.icns"

if [[ -n "${SIGNING_IDENTITY:-}" ]]; then
    codesign --force --timestamp --sign "$SIGNING_IDENTITY" "$artwork_bundle"
    codesign --force --timestamp --options runtime --sign "$SIGNING_IDENTITY" "$app/Contents/Resources/token-usage"
    codesign --force --timestamp --options runtime --sign "$SIGNING_IDENTITY" "$app"
else
    codesign --force --sign - "$artwork_bundle"
    codesign --force --sign - "$app/Contents/Resources/token-usage"
    codesign --force --sign - "$app"
fi
codesign --verify --deep --strict "$app"
ditto -c -k --keepParent "$app" "$staging/Clis-Token-Usage-macOS-arm64.zip"
cp "$app/Contents/Resources/token-usage" "$staging/Terminal/token-usage"
ditto -c -k "$staging/Terminal" "$staging/Clis-Token-Usage-terminal-macOS-arm64.zip"
mkdir "$staging/Clis-Token-Usage-server"
cp "${remote_payload[@]}" remote/install.sh remote/install.ps1 "$staging/Clis-Token-Usage-server/"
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
assets=(Clis-Token-Usage-macOS-arm64.zip Clis-Token-Usage-terminal-macOS-arm64.zip Clis-Token-Usage-server.zip update.json)
if [[ -n "${expected_signing_key:-}" ]]; then
    swift Scripts/sign-release.swift sign "$expected_signing_key" "$staging/${assets[0]}" "$staging/${assets[1]}" "$staging/${assets[2]}"
    assets+=("${assets[0]}.sig" "${assets[1]}.sig" "${assets[2]}.sig")
else
    rm -f -- "$output/${assets[0]}.sig" "$output/${assets[1]}.sig" "$output/${assets[2]}.sig"
fi
(
    cd "$staging"
    shasum -a 256 "${assets[@]}" > SHA256SUMS.txt
)
for asset in "${assets[@]}" SHA256SUMS.txt; do
    mv -f "$staging/$asset" "$output/$asset"
done
printf '%s\n' "$output"
