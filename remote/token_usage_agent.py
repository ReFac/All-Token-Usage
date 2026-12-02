#!/usr/bin/env python3
"""Compatibility entry point for the native SSH worker."""
import sys
from token_usage import run

if __name__ == "__main__":
    run(["agent", *sys.argv[1:]])
