#!/bin/sh
set -eu

here="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
target="${1:-${HOME}/.local/bin}"

if ! command -v python3 >/dev/null 2>&1 || ! python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))'; then
    echo 'Python 3.9 or later is required.' >&2
    exit 1
fi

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
if [ -d "$here/bin" ] && [ ! -f "$binary" ]; then
    echo "Download the Terminal archive for $variant." >&2
    exit 1
fi

mkdir -p -- "$target"
target="$(CDPATH='' cd -- "$target" && pwd)"
runtime="$target/.token-usage-runtime"
checksum() {
    python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$1"
}
if [ -e "$target/token-usage" ] && ! grep -q '^# Clis Token Usage portable launcher$' "$target/token-usage"; then
    if [ ! -f "$binary" ] || [ ! -f "$runtime/terminal.sha256" ] ||
       [ "$(checksum "$target/token-usage")" != "$(cat "$runtime/terminal.sha256")" ]; then
        echo "Another token-usage installation already exists in $target. Choose another installation directory." >&2
        exit 1
    fi
fi
mkdir -p -- "$runtime"
for resource in token_usage.py token_usage_agent.py portable_accounts.py portable_profiles.py extended_scan.py extended_logs.py extended_sqlite.py extended_hooks.py lmstudio_reader.py; do
    install -m 0644 "$here/$resource" "$runtime/$resource"
done
if [ -f "$binary" ]; then
    staged="$(mktemp "$target/.token-usage-install.XXXXXXXX")"
    trap 'rm -f -- "$staged"' EXIT
    install -m 0755 "$binary" "$staged"
    mv -f -- "$staged" "$target/token-usage"
    checksum "$target/token-usage" > "$runtime/terminal.sha256"
else
    cat > "$target/token-usage" <<'LAUNCHER'
#!/bin/sh
# Clis Token Usage portable launcher
directory="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
exec python3 "$directory/.token-usage-runtime/token_usage.py" "$@"
LAUNCHER
fi
cat > "$target/token-usage-agent" <<'LAUNCHER'
#!/bin/sh
# Clis Token Usage remote compatibility launcher
directory="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
exec python3 "$directory/.token-usage-runtime/token_usage_agent.py" "$@"
LAUNCHER
chmod 0755 "$target/token-usage" "$target/token-usage-agent"
echo "Installed $target/token-usage and $target/token-usage-agent"
case ":${PATH}:" in
    *":$target:"*) ;;
    *) echo "Add $target to PATH for non-interactive SSH commands." >&2 ;;
esac
