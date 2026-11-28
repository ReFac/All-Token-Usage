#!/bin/bash
set -eu
# Freeze the same stdlib readers shipped to SSH hosts for Macs without a Python installation.
repository="$(cd "$(dirname "$0")/.." && pwd)"
output="$1"
mkdir -p "$output"
output="$(cd "$output" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
if command -v uv >/dev/null; then
    runner=(uv run --isolated --python 3.14 --with 'pyinstaller==6.19.0' --)
else
    python3.14 -m venv "$scratch/env"
    "$scratch/env/bin/pip" install --disable-pip-version-check pyinstaller==6.19.0
    runner=(env "PATH=$scratch/env/bin:$PATH")
fi
cd "$scratch"
bundler=(python -m PyInstaller --clean --noconfirm --onefile --name token-usage-scan)
if [[ -n "${SIGNING_IDENTITY:-}" ]]; then
    bundler+=(--codesign-identity "$SIGNING_IDENTITY")
fi
"${runner[@]}" "${bundler[@]}" --paths "$repository/remote" --hidden-import compression.zstd \
    --distpath "$output" "$repository/remote/extended_scan.py"
"${runner[@]}" python - "$output" <<'PY'
import importlib.metadata
from pathlib import Path
import shutil
import sys

destination = Path(sys.argv[1]) / "ScannerLicenses"
destination.mkdir(exist_ok=True)
python_license = Path(sys.base_prefix, "lib", f"python{sys.version_info.major}.{sys.version_info.minor}", "LICENSE.txt")
shutil.copyfile(python_license, destination / "Python.txt")
for package in ("pyinstaller", "pyinstaller-hooks-contrib"):
    distribution = importlib.metadata.distribution(package)
    license_path = next(file for file in distribution.files if ".dist-info/licenses/" in str(file))
    shutil.copyfile(distribution.locate_file(license_path), destination / (package + ".txt"))
PY
