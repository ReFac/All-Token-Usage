#!/usr/bin/env python3
"""Compatibility entry point for the native desktop JSONL protocol."""
import sys
from token_usage import run

if __name__ == "__main__":
    args = sys.argv[1:]
    if not args:
        run(["__desktop-rpc"])
    elif args[0] == "--cli":
        run(args[1:])
    elif args[0] == "--agent":
        run(["agent", *args[1:]])
    else:
        sys.exit("Choose the JSONL protocol, --cli, or --agent.")
