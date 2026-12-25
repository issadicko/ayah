#!/bin/bash
# Construit build/Ayah-<version>.dmg, build/Ayah.dmg et l'empreinte SHA-256.
#
# Pour une app qui s'ouvre sans alerte chez les autres, il faut un certificat payant d'Apple :
#   AYAH_SIGN_ID="Developer ID Application: …" NOTARY_PROFILE=ayah scripts/make-dmg.sh
# NOTARY_PROFILE est le nom donné à `xcrun notarytool store-credentials`.
set -euo pipefail
cd "$(dirname "$0")/.."

scripts/build.sh release
if strings -a build/Ayah.app/Contents/MacOS/Ayah | grep -qF "$HOME"; then
  echo "Le binaire contient le chemin $HOME : arrêt." >&2; exit 1
fi
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' app/Info.plist)"
dmg="build/Ayah-$version.dmg"

staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT
ditto build/Ayah.app "$staging/Ayah.app"
ln -s /Applications "$staging/Applications"
rm -f "$dmg"
hdiutil create -volname "Ayah $version" -srcfolder "$staging" -format UDZO -quiet "$dmg"

if [ -n "${AYAH_SIGN_ID:-}" ]; then codesign --sign "$AYAH_SIGN_ID" --timestamp "$dmg"; fi
if [ -n "${NOTARY_PROFILE:-}" ]; then
  xcrun notarytool submit "$dmg" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$dmg"
fi
# Le site télécharge toujours ce nom : joins aussi ce fichier à chaque version publiée.
cp "$dmg" build/Ayah.dmg
(cd build && shasum -a 256 "Ayah-$version.dmg" | tee "Ayah-$version.dmg.sha256")
echo "Prêt : $dmg et build/Ayah.dmg"
