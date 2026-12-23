#!/bin/bash
# Lance tous les tests. Ils démarrent un sshd local, sans droits root.
set -euo pipefail
cd "$(dirname "$0")/.."
export MACOSX_DEPLOYMENT_TARGET=14.0
(cd core && cargo test -- --nocapture)
(cd core && cargo build --release --lib)
# SwiftPM ne surveille pas la bibliothèque Rust : on force l'édition de liens.
(cd app && rm -rf "$(swift build --show-bin-path)/AyahTests.xctest" && swift test)
