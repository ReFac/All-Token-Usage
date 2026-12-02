#!/usr/bin/env python3
"""Compatibility entry point for the native All Token Usage Terminal."""
import os
from pathlib import Path
import shutil
import subprocess
import sys


def run(args):
    name = "token-usage.exe" if os.name == "nt" else "token-usage"
    checkout = Path(__file__).resolve().parents[1]
    override = os.environ.get("TOKEN_USAGE_FRONTEND")
    if override:
        candidates = [Path(override)]
    else:
        candidates = [checkout / "terminal/target" / mode / name for mode in ("release", "debug")]
        if installed := shutil.which(name):
            candidates.append(Path(installed))
    executable = next((p for p in candidates if p.is_file() and os.access(p, os.X_OK)), None)
    if not executable:
        sys.exit("Install the native token-usage executable or build terminal/Cargo.toml.")
    command = [str(executable), *args]
    if os.name == "nt":
        sys.exit(subprocess.call(command))
    os.execv(command[0], command)


if __name__ == "__main__":
    run(sys.argv[1:])
