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
install -m 0755 "$here/token_usage_agent.py" "$target/token-usage-agent"
echo "Installed $target/token-usage-agent"
case ":${PATH}:" in
    *":$target:"*) ;;
    *) echo "Add $target to PATH for non-interactive SSH commands." >&2 ;;
esac
