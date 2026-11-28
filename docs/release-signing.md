# Release signing

The updater pins the publisher's Ed25519 public key. The default private key path is `~/Library/Application Support/Clis-Token-Usage Release Signing/ed25519.key`. Keep the signing key and its backup outside the checkout. A release machine can supply an explicit location using `RELEASE_SIGNING_KEY_PATH`.

Run `RELEASE_REQUIRE_SIGNATURE=1 ./Scripts/package.sh` to produce updateable archives. Each macOS archive has a Base64 `.zip.sig` sidecar. Upload both macOS archives, both signatures, the server archive, the manifest, and `SHA256SUMS.txt` to the same public stable GitHub Release. Use a `vMAJOR.MINOR.PATCH` tag that matches the packaged version.
