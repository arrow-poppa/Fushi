#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
cargo build --locked --release
bash verify_abi.sh target/release/libfushi_twitch.so
install -Dm755 target/release/libfushi_twitch.so prebuilt/linux-x64/libfushi_twitch.so
