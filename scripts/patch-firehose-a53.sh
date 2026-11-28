#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Builds libfirehose_kernel for ARM Cortex-A53 (ARMv8.0-A, no LSE atomics).
# Apple clang targeting arm64-apple-macosx uses `apple-m1` as the default CPU, so it emits
# ARMv8.1 LSE instructions (ldadd/cas/swp). The Redmi 9C's Cortex-A53 cores don't support them,
# so each one is an undefined instruction. Add `-mcpu=cortex-a53` to every OTHER_CFLAGS assignment.
set -euo pipefail

SRCROOT="${1:?usage: patch-firehose-a53.sh <libdispatch-srcroot>}"
XCDIR="$SRCROOT/xcodeconfig"
patched=0
for xc in "$XCDIR"/*.xcconfig; do
  if grep -qE '^OTHER_CFLAGS[^=]*=' "$xc"; then
    sed -i '' -E 's/^(OTHER_CFLAGS[^=]*=.*)$/\1 -mcpu=cortex-a53/' "$xc"
    patched=1
  fi
done
if [ "$patched" -eq 0 ]; then
  printf '\nOTHER_CFLAGS = $(inherited) -mcpu=cortex-a53\n' >> "$XCDIR/libfirehose_kernel.xcconfig"
fi
grep -nE '^OTHER_CFLAGS' "$XCDIR"/*.xcconfig || true
