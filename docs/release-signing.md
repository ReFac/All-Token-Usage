# Release signing

The updater pins the publisher's Ed25519 public key. The default private key path is `~/Library/Application Support/Clis-Token-Usage Release Signing/ed25519.key`. Keep the signing key and its backup outside the checkout. A release machine can supply an explicit location using `RELEASE_SIGNING_KEY_PATH`.

Run `RELEASE_REQUIRE_SIGNATURE=1 ./Scripts/package.sh` to build the macOS app, the native Terminal edition, and the portable Terminal and SSH edition. The public desktop release also ships `All-Token-Usage-windows-x64.exe`, `All-Token-Usage-ubuntu-x64.deb`, and `All-Token-Usage-ubuntu-x64.AppImage` from the desktop installer workflow.

Stage all six installers and archives with `update.json` in one directory. Run the signing command with the pinned public key and pass all six paths. The command signs and verifies the archives and puts the signatures in `update.json`.

```sh
swift Scripts/sign-release.swift manifest "$release_public_key" "$stage/update.json" \
    "$stage"/All-Token-Usage-*.zip "$stage"/All-Token-Usage-*.exe \
    "$stage"/All-Token-Usage-*.deb "$stage"/All-Token-Usage-*.AppImage
```

Generate `SHA256SUMS.txt` over the installers, archives and final `update.json`. Upload these eight files to one public stable GitHub Release. Use a `vMAJOR.MINOR.PATCH` tag that matches the packaged version. Keep the filenames stable for the updater and the README's latest download links.

Start the release notes with direct platform links for macOS, Windows, Ubuntu, and Terminal and SSH downloads. List the Ubuntu DEB as the standard installer and the AppImage as the portable option. Put checksum and manifest links in a collapsed verification section. Use English first, followed by Simplified Chinese. Mark the verified public release as latest. For clients older than 1.6.7, download and install the new package once to switch to the new update format.

## Apple signing for the desktop and widgets

On a Mac with a Developer ID Application identity and credentials saved with Apple's notarytool, set the identity name and Keychain profile before packaging.

```sh
SIGNING_IDENTITY='Developer ID Application: Your Organization (TEAMID)' \
NOTARYTOOL_PROFILE='release-notary' \
RELEASE_REQUIRE_SIGNATURE=1 ./Scripts/package.sh
```

The build signs the native executables, bundled scanner libraries, widget extension and host. It submits the app to Apple, staples the accepted ticket and checks Gatekeeper before producing the final signed archive. The host and extension use a shared, team-prefixed app group. After installing a distribution build, verify the five layouts in the macOS widget gallery. [Apple's guide to notarization](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)
