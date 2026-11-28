# Zstandard decoder

This directory contains the Zstandard v1.6.0 decoder from Meta Platforms, Inc.
and affiliates. The upstream tag points to commit
`916e8e70b33317d469a41ee837e47317807815c8`.

Generate `zstddeclib.c` by running `./create_single_file_decoder.sh` from
`build/single_file_libs` in the upstream checkout. The public headers are
`lib/zstd.h` and `lib/zstd_errors.h`. All files and `LICENSE` are copied unchanged.

[Upstream release](https://github.com/meta/zstd/releases/tag/v1.6.0)
