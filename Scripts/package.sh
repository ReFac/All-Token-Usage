#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
if [[ -n "${NOTARYTOOL_PROFILE:-}" && -z "${SIGNING_IDENTITY:-}" ]]; then
    echo "Set SIGNING_IDENTITY to a Developer ID Application identity when using NOTARYTOOL_PROFILE." >&2
    exit 1
fi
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
cargo="${CARGO:-$(command -v cargo || printf '%s' "$HOME/.cargo/bin/cargo")}"
rust_target="$PWD/.build/rust-terminal"
MACOSX_DEPLOYMENT_TARGET=26.0 "$cargo" build --release --locked --manifest-path terminal/Cargo.toml \
    --target aarch64-apple-darwin --target-dir "$rust_target"
terminal_executable="$rust_target/aarch64-apple-darwin/release/token-usage"
output="${TOKEN_USAGE_DIST_DIR:-$PWD/dist}"
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT
mkdir -p "$output" "$staging/AppIcon.iconset"

app="$staging/All Token Usage.app"
desktop_archive="All-Token-Usage-macOS-arm64.zip"
terminal_archive="All-Token-Usage-terminal-macOS-arm64.zip"
server_folder="All-Token-Usage-server"
server_archive="$server_folder.zip"
artwork_bundle="$app/Contents/Resources/CLIsTokenUsage_UsageApp.bundle"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/RemoteAgent" "$staging/Terminal/RemoteAgent"
remote_payload=(remote/token_usage.py remote/token_usage_agent.py remote/portable_accounts.py remote/portable_profiles.py remote/extended_scan.py remote/extended_logs.py remote/extended_sqlite.py remote/extended_hooks.py remote/lmstudio_reader.py)
cp "${remote_payload[@]}" "$app/Contents/Resources/RemoteAgent/"
cp "${remote_payload[@]}" "$staging/Terminal/RemoteAgent/"
Scripts/build-scanner.sh "$staging/scanner"
cp -R "$staging/scanner/ScannerLicenses" "$app/Contents/Resources/"
cp -R "$staging/scanner/ScannerLicenses" "$staging/Terminal/"
install -m 755 "$staging/scanner/token-usage-scan" "$app/Contents/Resources/RemoteAgent/token-usage-scan"
cp Packaging/Info.plist "$app/Contents/Info.plist"
cp -R "$products/CLIsTokenUsage_UsageApp.bundle" "$artwork_bundle"
install -m 755 "$products/TokenUsage" "$app/Contents/MacOS/TokenUsage"
install -m 755 "$terminal_executable" "$app/Contents/Resources/token-usage"
install -m 755 "$products/token-usage-native" "$app/Contents/Resources/RemoteAgent/token-usage-native"
swiftc Scripts/make-icon.swift Sources/UsageApp/AppIconArtwork.swift -o "$staging/make-icon"
"$staging/make-icon" "$staging/AppIcon.iconset"
cp Sources/CZstd/LICENSE "$app/Contents/Resources/Zstandard-LICENSE"
cp Sources/CZstd/LICENSE "$staging/Terminal/Zstandard-LICENSE"
iconutil --convert icns "$staging/AppIcon.iconset" --output "$app/Contents/Resources/AppIcon.icns"
Scripts/build-widgets.sh "$app" "$staging"
widget="$app/Contents/PlugIns/UsageWidgets.appex"

if [[ -n "${SIGNING_IDENTITY:-}" ]]; then
    codesign --force --timestamp --options runtime --sign "$SIGNING_IDENTITY" "$app/Contents/Resources/RemoteAgent/token-usage-scan"
    codesign --force --timestamp --sign "$SIGNING_IDENTITY" "$artwork_bundle"
    codesign --force --timestamp --options runtime --sign "$SIGNING_IDENTITY" "$app/Contents/Resources/token-usage"
    codesign --force --timestamp --options runtime --sign "$SIGNING_IDENTITY" "$app/Contents/Resources/RemoteAgent/token-usage-native"
    team_id="$(codesign --display --verbose=2 "$app/Contents/Resources/token-usage" 2>&1 | sed -nE 's/^TeamIdentifier=([A-Z0-9]{10})$/\1/p')"
    if [[ -n "$team_id" ]]; then
        widget_group="$team_id.io.github.clis-token-usage.widgets"
        host_entitlements="$staging/widget-host.entitlements"
        widget_entitlements="$staging/widget-extension.entitlements"
        for plist in "$app/Contents/Info.plist" "$widget/Contents/Info.plist"; do
            /usr/libexec/PlistBuddy -c "Add :UsageWidgetAppGroup string $widget_group" "$plist"
        done
        printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict/></plist>\n' > "$host_entitlements"
        /usr/libexec/PlistBuddy -c 'Add :com.apple.security.application-groups array' \
            -c "Add :com.apple.security.application-groups:0 string $widget_group" "$host_entitlements"
        cp "$host_entitlements" "$widget_entitlements"
        /usr/libexec/PlistBuddy -c 'Add :com.apple.security.app-sandbox bool true' "$widget_entitlements"
        codesign --force --timestamp --options runtime --entitlements "$widget_entitlements" --sign "$SIGNING_IDENTITY" "$widget"
        codesign --force --timestamp --options runtime --entitlements "$host_entitlements" --sign "$SIGNING_IDENTITY" "$app"
    else
        codesign --force --timestamp --options runtime --entitlements Packaging/Widgets-Local.entitlements --sign "$SIGNING_IDENTITY" "$widget"
        codesign --force --timestamp --options runtime --sign "$SIGNING_IDENTITY" "$app"
    fi
else
    codesign --force --sign - "$app/Contents/Resources/RemoteAgent/token-usage-scan"
    codesign --force --sign - "$artwork_bundle"
    codesign --force --sign - "$app/Contents/Resources/token-usage"
    codesign --force --sign - "$app/Contents/Resources/RemoteAgent/token-usage-native"
    codesign --force --entitlements Packaging/Widgets-Local.entitlements --sign - "$widget"
    codesign --force --sign - "$app"
fi
codesign --verify --deep --strict "$app"
if [[ -n "${NOTARYTOOL_PROFILE:-}" ]]; then
    ditto -c -k --keepParent "$app" "$staging/notary-submission.zip"
    xcrun notarytool submit "$staging/notary-submission.zip" --keychain-profile "$NOTARYTOOL_PROFILE" --wait
    xcrun stapler staple "$app"
    xcrun stapler validate "$app"
    spctl --assess --type execute "$app"
fi
ditto -c -k --keepParent "$app" "$staging/$desktop_archive"
cp "$app/Contents/Resources/RemoteAgent/token-usage-scan" "$staging/Terminal/RemoteAgent/"
cp "$app/Contents/Resources/RemoteAgent/token-usage-native" "$staging/Terminal/RemoteAgent/"
cp "$app/Contents/Resources/token-usage" "$staging/Terminal/token-usage"
cp remote/SOURCE_FORMATS.md "$staging/Terminal/"

ditto -c -k "$staging/Terminal" "$staging/$terminal_archive"
server_binaries=(--binary "macos-arm64=$app/Contents/Resources/token-usage")
archives=("$desktop_archive" "$terminal_archive" "$server_archive")
if [[ -n "${TERMINAL_SERVER_BIN_DIR:-}" ]]; then
    server_binaries+=(--binary-directory "$TERMINAL_SERVER_BIN_DIR")
    for variant in linux-x64 linux-arm64 windows-x64 windows-arm64; do
        filename="token-usage"
        if [[ "$variant" == windows-* ]]; then filename="$filename.exe"; fi
        executable="$TERMINAL_SERVER_BIN_DIR/$variant/$filename"
        if [[ -f "$executable" ]]; then
            asset="All-Token-Usage-terminal-$variant.zip"
            python3 Scripts/package-terminal.py --output "$staging/$asset" --binary "$variant=$executable"
            archives+=("$asset")
        fi
    done
fi
python3 Scripts/package-terminal.py --output "$staging/$server_archive" "${server_binaries[@]}"

release_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Packaging/Info.plist)"
tag="v$release_version"
test "$(CFFIXED_USER_HOME="$staging" "$app/Contents/Resources/token-usage" --version)" = "token-usage $release_version"
test "$(CFFIXED_USER_HOME="$staging" "$products/token-usage-native" --version)" = "token-usage $release_version"
repo="${GITHUB_REPOSITORY:-ReFac/All-Token-Usage}"
cat > "$staging/update.json" <<MANIFEST
{
  "version": "$release_version",
  "url": "https://github.com/$repo/releases/tag/$tag"
}
MANIFEST
assets=("${archives[@]}" update.json)
if [[ -n "${expected_signing_key:-}" ]]; then
    archive_paths=()
    for archive in "${archives[@]}"; do
        archive_paths+=("$staging/$archive")
    done
    swift Scripts/sign-release.swift manifest "$expected_signing_key" "$staging/update.json" "${archive_paths[@]}"
fi
(
    cd "$staging"
    shasum -a 256 "${assets[@]}" > SHA256SUMS.txt
)
for asset in "${assets[@]}" SHA256SUMS.txt; do
    mv -f "$staging/$asset" "$output/$asset"
done
# Retire the files produced by previous versions of this packager.
for archive in Clis-Token-Usage-{macOS-arm64,terminal-macOS-arm64,server}.zip; do
    rm -f -- "$output/$archive" "$output/$archive.sig"
done
for archive in "${archives[@]}"; do
    rm -f -- "$output/$archive.sig"
done
printf '%s\n' "$output"
