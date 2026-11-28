#!/bin/sh
set -eu

here="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
target="${1:-${HOME}/.local/bin}"

if ! command -v python3 >/dev/null 2>&1 || ! python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))'; then
    echo 'Python 3.9 or later is required.' >&2
    exit 1
fi

mkdir -p -- "$target"
target="$(CDPATH='' cd -- "$target" && pwd)"
if [ -e "$target/token-usage" ] && ! grep -q '^# Clis Token Usage portable launcher$' "$target/token-usage"; then
    echo "Another token-usage installation already exists in $target. Choose another installation directory." >&2
    exit 1
fi
runtime="$target/.token-usage-runtime"
mkdir -p -- "$runtime"
for resource in token_usage.py token_usage_agent.py portable_accounts.py portable_profiles.py; do
    install -m 0644 "$here/$resource" "$runtime/$resource"
done
cat > "$target/token-usage" <<'LAUNCHER'
#!/bin/sh
# Clis Token Usage portable launcher
directory="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
exec python3 "$directory/.token-usage-runtime/token_usage.py" "$@"
LAUNCHER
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
