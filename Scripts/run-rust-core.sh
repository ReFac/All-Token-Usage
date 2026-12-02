#!/bin/sh
# Resolve a checkout's Rust core once per SwiftPM process.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cargo_bin=${CARGO:-$(command -v cargo || echo "$HOME/.cargo/bin/cargo")}
target_dir="$repo/.build/rust-core"
"$cargo_bin" build --quiet --locked --manifest-path "$repo/terminal/Cargo.toml" --target-dir "$target_dir"
printf '%s\n' "$target_dir/debug/token-usage"
