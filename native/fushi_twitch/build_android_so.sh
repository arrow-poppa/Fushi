#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
export ANDROID_NDK_HOME="${1:?NDK root required}"
shift
args=(ndk --platform 24 -o prebuilt/android)
for abi in "$@"; do args+=(-t "$abi"); done
cargo "${args[@]}" build --release --locked
