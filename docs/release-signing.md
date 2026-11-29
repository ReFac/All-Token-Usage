# Release signing

The updater pins the publisher's Ed25519 public key. The default private key path is `~/Library/Application Support/Clis-Token-Usage Release Signing/ed25519.key`. Keep the signing key and its backup outside the checkout. A release machine can supply an explicit location using `RELEASE_SIGNING_KEY_PATH`.

Run `RELEASE_REQUIRE_SIGNATURE=1 ./Scripts/package.sh` to produce updateable archives. Each edition archive has a Base64 `.zip.sig` sidecar. Upload all edition archives with their signatures, the manifest, and `SHA256SUMS.txt` to the same public stable GitHub Release. Use a `vMAJOR.MINOR.PATCH` tag that matches the packaged version.

Publish both desktop archives. `All-Token-Usage-macOS-arm64.zip` contains **All Token Usage.app** for new installs. `Clis-Token-Usage-macOS-arm64.zip` contains the same signed app under the previous bundle filename so older updaters can install it. Sign each archive separately.

The public desktop release ships the Windows x64 installer and the Ubuntu x64 DEB and AppImage. Sign each installer, upload its `.sig` sidecar, and include both files in the release's checksum manifest. Keep the existing asset filenames for the updater and the latest-download links in the README.

Start the release notes with direct platform links for macOS, Windows, Ubuntu, and Terminal and SSH downloads. List the Ubuntu DEB as the standard installer and the AppImage as the portable option. Put checksum and legacy-archive links in a collapsed verification section. Use English first, followed by Simplified Chinese. Mark the verified public release as latest.

## Apple signing for the desktop and widgets

On a Mac with a Developer ID Application identity and credentials saved with Apple's notarytool, set the identity name and Keychain profile before packaging.

```sh
SIGNING_IDENTITY='Developer ID Application: Your Organization (TEAMID)' \
NOTARYTOOL_PROFILE='release-notary' \
RELEASE_REQUIRE_SIGNATURE=1 ./Scripts/package.sh
```

The build signs the native executables, bundled scanner libraries, widget extension and host. It submits the app to Apple, staples the accepted ticket and checks Gatekeeper before producing the final signed archive. The host and extension use a shared, team-prefixed app group. After installing a distribution build, verify the five layouts in the macOS widget gallery. [Apple's guide to notarization](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)
