#!/usr/bin/env bash
# Rebuilds the Rust engine and refreshes everything the Xcode project
# links: libconcat_ios_engine.a and the UniFFI Swift bindings.
#
# Layout expected (the workspace this repo lives in):
#
#   concat-ios/
#     upstream/   a checkout of https://github.com/jub0t/concat
#     Concat/     this repo — engine/ is this folder, Concat/ the app
#
# Toolchain: upstream pins Rust 1.95.0 (src/rust-toolchain.toml); the
# engine workspace installs it under concat-ios/rust-home when the
# RUSTUP_HOME/CARGO_HOME below are used. Needs the aarch64-apple-ios
# target on the pinned toolchain:
#
#   rustup target add aarch64-apple-ios --toolchain 1.95.0
#
# This script builds the engine WITHOUT the `media` feature (no
# FFmpeg): the probe verb then refuses and the shell uses AVFoundation.
# The media build (concat-media answering probe) happens on a macOS
# runner — see .github/workflows/build-engine.yml in the app repo —
# because it needs the iPhoneOS SDK and an iOS FFmpeg (FFMPEG_DIR).
#
# Note: the iOS staticlib builds on Linux (rustc archives Mach-O arm64
# objects; no Apple SDK is involved — nothing is linked until Xcode
# links the app). The cdylib crate-type is deliberately not built for
# the Apple target; uniffi-bindgen reads the metadata from the host
# staticlib instead.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
app_engine="$here/../Concat/Engine"
export RUSTUP_HOME=${RUSTUP_HOME:-"$here/../../rust-home"}
export CARGO_HOME=${CARGO_HOME:-"$RUSTUP_HOME/cargo"}
export PATH="$CARGO_HOME/bin:$PATH"

cd "$here"
cargo build --release --target aarch64-apple-ios
cargo build --release

bindings=$(mktemp -d)
(cd bindgen && cargo run -q --release -- generate \
  --library "$here/target/release/libconcat_ios_engine.a" \
  --language swift --out-dir "$bindings")

cp "$here/target/aarch64-apple-ios/release/libconcat_ios_engine.a" "$app_engine/"
cp "$bindings/concat_ios_engine.swift" "$app_engine/"
cp "$bindings/concat_ios_engineFFI.h" "$app_engine/FFI/"
# The module map must be named module.modulemap for the compiler to
# discover it in the include path.
cp "$bindings/concat_ios_engineFFI.modulemap" "$app_engine/FFI/module.modulemap"
echo "engine rebuilt: $app_engine"
