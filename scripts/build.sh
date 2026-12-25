#!/bin/bash
# Compile le moteur Rust, génère les liaisons Swift et assemble build/Ayah.app.
# Usage : scripts/build.sh [debug|release]
set -euo pipefail
cd "$(dirname "$0")/.."
config="${1:-release}"
export MACOSX_DEPLOYMENT_TARGET=14.0
# Rust écrit le chemin des sources dans le binaire : on retire le dossier personnel de celui qui construit.
export RUSTFLAGS="${RUSTFLAGS:-} --remap-path-prefix=$HOME=~"

(cd core && cargo build --release --lib)

# Les liaisons ne changent que si l'API Rust change : on évite de recompiler Swift pour rien.
gen="$(mktemp -d)"
trap 'rm -rf "$gen"' EXIT
(cd core && cargo run -q --features bindgen --bin uniffi-bindgen -- \
  generate --language swift --no-format --out-dir "$gen" target/release/libayah_core.a)
copy_if_changed() { cmp -s "$1" "$2" || cp "$1" "$2"; }
copy_if_changed "$gen/ayah_core.swift" app/Sources/AyahCore/ayah_core.swift
copy_if_changed "$gen/ayah_coreFFI.h" app/Sources/CAyah/include/ayah_coreFFI.h

# SwiftPM ne surveille pas la bibliothèque Rust : on force l'édition de liens.
bin="$(cd app && swift build -c "$config" --show-bin-path)"
if [ core/target/release/libayah_core.a -nt "$bin/Ayah" ]; then rm -f "$bin/Ayah"; fi
(cd app && swift build -c "$config" --product Ayah)

app=build/Ayah.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/Ayah" "$app/Contents/MacOS/Ayah"
cp app/Info.plist "$app/Contents/Info.plist"
[ -f app/AppIcon.icns ] && cp app/AppIcon.icns "$app/Contents/Resources/"
for bundle in "$bin"/*.bundle; do [ -e "$bundle" ] && cp -R "$bundle" "$app/Contents/Resources/"; done
# Signature locale. Pour distribuer l'app, passer un certificat dans AYAH_SIGN_ID.
codesign --force --deep --options runtime --sign "${AYAH_SIGN_ID:--}" "$app"
echo "$app"
