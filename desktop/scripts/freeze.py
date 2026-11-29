"""Bundle the portable collector for the current desktop platform."""

from argparse import ArgumentParser
from importlib.metadata import distribution
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile


REPOSITORY = Path(__file__).resolve().parents[2]
COLLECTOR = REPOSITORY / "desktop" / "build" / "collector"
NAME = "token-usage-bridge"
NATIVE_ARCH = {"AMD64": "x64", "x86_64": "x64", "ARM64": "arm64", "aarch64": "arm64", "arm64": "arm64"}


def copy_licenses(destination):
    destination.mkdir()
    for relative in ("LICENSE.txt", f"lib/python{sys.version_info.major}.{sys.version_info.minor}/LICENSE.txt"):
        license_path = Path(sys.base_prefix, relative)
        if license_path.is_file():
            shutil.copyfile(license_path, destination / "Python.txt")
            break
    else:
        raise RuntimeError("Could not locate the bundled Python runtime license.")
    for name in ("pyinstaller", "pyinstaller-hooks-contrib"):
        package = distribution(name)
        files = [file for file in package.files or () if ".dist-info/licenses/" in file.as_posix()]
        if not files:
            raise RuntimeError(f"Could not locate the {name} license.")
        for index, file in enumerate(files):
            suffix = f"-{index + 1}" if len(files) > 1 else ""
            shutil.copyfile(package.locate_file(file), destination / f"{name}{suffix}.txt")


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=("x64", "arm64"), help="Verify the Python interpreter's target architecture.")
    args = parser.parse_args()
    if args.arch and NATIVE_ARCH.get(platform.machine()) != args.arch:
        parser.error(f"Native Python architecture must be {args.arch}, found {platform.machine()}.")

    COLLECTOR.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="collector-", dir=COLLECTOR.parent) as folder:
        scratch = Path(folder)
        subprocess.run(
            [sys.executable, "-m", "PyInstaller", "--clean", "--noconfirm", "--onedir",
             "--name", NAME, "--paths", str(REPOSITORY / "remote"), "--hidden-import", "compression.zstd",
             str(REPOSITORY / "remote" / "desktop_bridge.py")],
            cwd=scratch, env={**os.environ, "PYINSTALLER_CONFIG_DIR": str(scratch / "cache")}, check=True,
        )
        bundled = scratch / "dist" / NAME
        copy_licenses(bundled / "Licenses")
        if COLLECTOR.exists():
            shutil.rmtree(COLLECTOR)
        bundled.rename(COLLECTOR)


if __name__ == "__main__":
    main()
