#!/bin/sh
set -eu

here="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
target="${1:-${HOME}/.local/bin}"

platform="$(uname -s)"
machine="$(uname -m)"
if [ "$platform" = Darwin ]; then
    if [ "$(uname -m)" != arm64 ] || [ "$(sw_vers -productVersion | cut -d. -f1)" -lt 26 ]; then
        echo 'The Mac edition requires Apple Silicon and macOS 26 or later.' >&2
        exit 1
    fi
    variant=macos-arm64
elif [ "$platform" = Linux ]; then
    case "$machine" in
        x86_64) variant=linux-x64 ;;
        aarch64|arm64) variant=linux-arm64 ;;
        *) echo "Unsupported Linux architecture: $machine" >&2; exit 1 ;;
    esac
else
    echo "Unsupported Terminal platform: $platform" >&2
    exit 1
fi

binary="$here/bin/$variant/token-usage"
if [ ! -f "$binary" ]; then
    manifest="$here/../terminal/Cargo.toml"
    if [ ! -d "$here/bin" ] && [ -f "$manifest" ]; then
        build_dir="$here/../terminal/target"
        cargo_bin="${CARGO:-cargo}"
        if ! command -v "$cargo_bin" >/dev/null 2>&1 && [ -x "$HOME/.cargo/bin/cargo" ]; then cargo_bin="$HOME/.cargo/bin/cargo"; fi
        "$cargo_bin" build --locked --release --manifest-path "$manifest" --target-dir "$build_dir"
        binary="$build_dir/release/token-usage"
    else
        echo "Download the Terminal archive for $variant." >&2
        exit 1
    fi
fi
mkdir -p -- "$target"
target="$(CDPATH='' cd -- "$target" && pwd)"
runtime="$target/.token-usage-runtime"
checksum() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum < "$1" | awk '{print $1}'
    else
        shasum -a 256 < "$1" | awk '{print $1}'
    fi
}
if [ -e "$target/token-usage" ] && ! grep -q '^# Clis Token Usage portable launcher$' "$target/token-usage"; then
    existing="$(checksum "$target/token-usage")"
    if [ "$existing" != "$(checksum "$binary")" ] && {
       [ ! -f "$runtime/terminal.sha256" ] || [ "$existing" != "$(cat "$runtime/terminal.sha256")" ]; }; then
        echo "Another token-usage installation already exists in $target. Choose another installation directory." >&2
        exit 1
    fi
fi
if [ -e "$target/token-usage-agent" ] && ! grep -q '^# Clis Token Usage remote compatibility launcher$' "$target/token-usage-agent"; then
    echo "Another token-usage-agent already exists in $target. Choose another installation directory." >&2
    exit 1
fi
mkdir -p -- "$runtime"
for peer in macos-arm64 linux-x64 linux-arm64 windows-x64 windows-arm64; do
    [ "$peer" != "$variant" ] || continue
    case "$peer" in windows-*) command_name=token-usage.exe ;; *) command_name=token-usage ;; esac
    source_binary="$here/bin/$peer/$command_name"
    if [ -f "$source_binary" ]; then
        mkdir -p -- "$runtime/bin/$peer"
        staged="$(mktemp "$runtime/bin/$peer/.token-usage.XXXXXXXX")"
        install -m 0755 "$source_binary" "$staged"
        mv -f -- "$staged" "$runtime/bin/$peer/$command_name"
    fi
done
staged="$(mktemp "$target/.token-usage-install.XXXXXXXX")"
trap 'rm -f -- "$staged"' EXIT
install -m 0755 "$binary" "$staged"
mv -f -- "$staged" "$target/token-usage"
staged="$(mktemp "$runtime/.receipt.XXXXXXXX")"
checksum "$target/token-usage" > "$staged"
mv -f -- "$staged" "$runtime/terminal.sha256"
staged="$(mktemp "$target/.agent-launcher.XXXXXXXX")"
cat > "$staged" <<'LAUNCHER'
#!/bin/sh
# Clis Token Usage remote compatibility launcher
directory="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
exec "$directory/token-usage" agent "$@"
LAUNCHER
chmod 0755 "$staged"
mv -f -- "$staged" "$target/token-usage-agent"
echo "Installed $target/token-usage and $target/token-usage-agent"
case ":${PATH}:" in
    *":$target:"*) ;;
    *) echo "Add $target to PATH for non-interactive SSH commands." >&2 ;;
esac
