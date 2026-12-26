#!/usr/bin/env bash
# Compare this package with the Rust version, bit by bit. Needs cargo (https://rustup.rs).
#
#   scripts/compare.sh [FOLDER…]
#
# A FOLDER holds recordings as pairs NAME.mic.wav and NAME.ref.wav, 16 kHz mono 16-bit.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cargo build --release --locked --manifest-path "$root/Reference/Cargo.toml"
swift build -c release --package-path "$root" --product aec3-check
"$root/.build/release/aec3-check" "$root/Reference/target/release/libaec3_reference.dylib" "$@"
