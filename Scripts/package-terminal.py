#!/usr/bin/env python3
"""Package Rust binaries with the portable provider adapters and installers."""

import argparse
from pathlib import Path
import zipfile

ROOT = Path(__file__).resolve().parents[1]
ARCHIVE_DIR = "All-Token-Usage-server"
VARIANTS = ("macos-arm64", "linux-x64", "linux-arm64", "windows-x64", "windows-arm64")
PAYLOAD = (
    "token_usage.py", "token_usage_agent.py", "portable_accounts.py", "portable_profiles.py",
    "extended_scan.py", "extended_logs.py", "extended_sqlite.py", "extended_hooks.py",
    "lmstudio_reader.py", "install.sh", "install.ps1", "README.md", "SOURCE_FORMATS.md",
)


def executable(variant):
    return "token-usage.exe" if variant.startswith("windows-") else "token-usage"


def add_file(archive, source, name, executable=False):
    entry = zipfile.ZipInfo.from_file(source, arcname=f"{ARCHIVE_DIR}/{name}")
    entry.create_system = 3
    entry.external_attr = (0o100755 if executable else 0o100644) << 16
    archive.writestr(entry, source.read_bytes(), compress_type=zipfile.ZIP_DEFLATED, compresslevel=6)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--binary", action="append", default=[], metavar="PLATFORM=PATH")
    parser.add_argument("--binary-directory", type=Path, help="Path containing PLATFORM/token-usage[.exe] binaries")
    options = parser.parse_args()
    binaries = {}
    if options.binary_directory:
        for variant in VARIANTS:
            path = options.binary_directory / variant / executable(variant)
            if path.is_file():
                binaries[variant] = path
    for binary in options.binary:
        variant, sep, path = binary.partition("=")
        if not sep or variant not in VARIANTS or not Path(path).is_file():
            parser.error(f"Invalid Terminal binary {binary}")
        binaries[variant] = Path(path)
    if not binaries:
        parser.error("Choose at least one Rust binary to package.")

    options.output.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(options.output, "w") as archive:
        for name in PAYLOAD:
            add_file(archive, ROOT / "remote" / name, name, executable=name == "install.sh")
        add_file(archive, ROOT / "LICENSE", "LICENSE")
        add_file(archive, ROOT / "Sources/UsageApp/ProviderLogos/TokenTracker-LICENSE.txt", "TokenTracker-LICENSE.txt")
        for variant, binary in binaries.items():
            add_file(archive, binary, f"bin/{variant}/{executable(variant)}", executable=True)


if __name__ == "__main__":
    main()
