#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/android/env.sh"
cargo ndk --platform 21 --target aarch64-linux-android build --locked --release --features flutter,hwcodec
