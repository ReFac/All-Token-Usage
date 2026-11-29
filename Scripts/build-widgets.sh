#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
app="$1"
scratch="$2"
plugin="$app/Contents/PlugIns/UsageWidgets.appex"
resources="$plugin/Contents/Resources"
metadata="$scratch/WidgetMetadata"
mkdir -p "$plugin/Contents/MacOS" "$resources" "$metadata"

host_info="$app/Contents/Info.plist"
extension_info="$plugin/Contents/Info.plist"
widget_id="$(plutil -extract CFBundleIdentifier raw "$host_info").widgets"
executable="$plugin/Contents/MacOS/UsageWidgets"
cp Packaging/Widgets-Info.plist "$extension_info"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $widget_id" "$extension_info"
/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $(plutil -extract CFBundleShortVersionString raw "$host_info")" "$extension_info"
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $(plutil -extract CFBundleVersion raw "$host_info")" "$extension_info"
cp -R Sources/UsageWidgets/Resources/. "$resources/"

# Widget Gallery looks up the localized app name separately from each widget's title.
app_name="$(plutil -extract CFBundleDisplayName raw "$host_info")"
name_strings="$metadata/InfoPlist.strings"
plutil -create binary1 "$name_strings"
plutil -insert CFBundleName -string "$app_name" "$name_strings"
plutil -insert CFBundleDisplayName -string "$app_name" "$name_strings"
for language in en zh-Hans; do
    for resource_directory in "$app/Contents/Resources" "$resources"; do
        mkdir -p "$resource_directory/$language.lproj"
        cp "$name_strings" "$resource_directory/$language.lproj/InfoPlist.strings"
    done
done
mkdir -p "$resources/ProviderLogos"
cp -R Sources/UsageApp/ProviderLogos/. "$resources/ProviderLogos/"

sources=("$PWD"/Sources/UsageWidgets/*.swift "$PWD"/Sources/WidgetData/*.swift)
sdk="$(xcrun --sdk macosx --show-sdk-path)"
toolchain="$(dirname "$(dirname "$(dirname "$(xcrun --find swiftc)")")")"
xcode_version="$(xcrun xcodebuild -version | sed -n 's/^Build version //p')"
printf '%s\n' "${sources[@]}" > "$metadata/sources"
printf '%s\n' "$metadata/UsageWidgets.swiftconstvalues" > "$metadata/constants"
cat > "$metadata/protocols.json" <<'PROTOCOLS'
["AppIntent", "WidgetConfigurationIntent", "AppEnum", "AppEntity", "EntityQuery", "EntityStringQuery"]
PROTOCOLS

# Extract constants in the frontend so the build also works with Xcode 26's Swift driver.
xcrun --sdk macosx swiftc -frontend -c -swift-version 6 -module-name UsageWidgets -parse-as-library \
    -sdk "$sdk" -target arm64-apple-macos26.0 -application-extension -O \
    -const-gather-protocols-file "$metadata/protocols.json" \
    -emit-const-values-path "$metadata/UsageWidgets.swiftconstvalues" \
    -o "$metadata/UsageWidgets.o" "${sources[@]}"
test -s "$metadata/UsageWidgets.swiftconstvalues"
# Match Xcode's app-extension entry point and keep the Swift WidgetBundle main
# available for WidgetKit to load.
xcrun --sdk macosx swiftc -sdk "$sdk" -target arm64-apple-macos26.0 -application-extension \
    -framework Foundation -Xlinker -e -Xlinker _NSExtensionMain \
    -o "$executable" "$metadata/UsageWidgets.o"
xcrun appintentsmetadataprocessor --force --output "$resources" --module-name UsageWidgets \
    --toolchain-dir "$toolchain" --sdk-root "$sdk" --xcode-version "$xcode_version" \
    --platform-family macOS --deployment-target 26.0 --target-triple arm64-apple-macos26.0 \
    --bundle-identifier "$widget_id" --binary-file "$executable" --compile-time-extraction \
    --source-file-list "$metadata/sources" --swift-const-vals-list "$metadata/constants"
test -s "$resources/Metadata.appintents/extract.actionsdata"
