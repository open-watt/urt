#!/usr/bin/env bash
set -euo pipefail
toolchain=arm-gnu-toolchain-15.2.rel1-x86_64-aarch64-none-elf
cd "$RUNNER_TEMP"
curl -fLsS --retry 3 "https://developer.arm.com/-/media/Files/downloads/gnu/15.2.rel1/binrel/$toolchain.tar.xz" -o "$toolchain.tar.xz"
echo "66f7ce7c1bf662f589a4caf440812375f3cd8000a033ccf0971127a0726d6921  $toolchain.tar.xz" | sha256sum -c -
tar -xJf "$toolchain.tar.xz"
echo "$RUNNER_TEMP/$toolchain/bin" >> "$GITHUB_PATH"
