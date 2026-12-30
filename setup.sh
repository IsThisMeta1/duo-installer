#!/bin/bash
# Sets up Duo Installer with your own Apple account. Safe to run again after an update.
# --build-only: makes test certificates and builds both apps without signing or installing anything.
set -euo pipefail; cd "$(dirname "$0")"; ROOT="$PWD"; L="$ROOT/local"; mkdir -p "$L"; chmod 700 "$L"
say(){ printf '\n\033[1m%s\033[0m\n' "$*"; }; die(){ echo "Stopped: $*" >&2; exit 1; }
ONLY=""; [ "${1:-}" != --build-only ] || ONLY=1
xcrun devicectl --version >/dev/null 2>&1 || die "install Xcode from the App Store, open it once, then run this again."
HOST="$(scutil --get LocalHostName | tr 'A-Z' 'a-z').local"
if [ -n "$ONLY" ]; then UDID=test; APP=local.duoinstaller; FOLDER="$HOME/Signed Apps"
elif [ -f "$L/setup.env" ]; then . "$L/setup.env"; say "Using your saved settings (delete the local folder to start over)"
else
  say "1. Your signing certificate"
  ID=$(security find-identity -v -p codesigning | grep '"Apple Development' | head -1 | awk '{print $2}'); [ -n "$ID" ] || die "add your Apple account in Xcode › Settings › Accounts and create an Apple Development certificate."
  NAME=$(security find-identity -v -p codesigning | grep "$ID" | head -1 | sed 's/.*"\(.*\)"/\1/')
  TEAM=$(security find-certificate -c "$NAME" -p | openssl x509 -noout -subject | sed -E 's/.*OU ?= ?([A-Z0-9]{10}).*/\1/'); [ ${#TEAM} = 10 ] || die "couldn't read your team ID."
  echo "Using: $NAME"
  say "2. Your iPhone"
  J=$(mktemp); xcrun devicectl list devices --json-output "$J" >/dev/null
  LIST=$(python3 -I -c 'import json,sys
for d in json.load(open(sys.argv[1]))["result"]["devices"]:
    h=d.get("hardwareProperties",{})
    if h.get("platform")=="iOS" and h.get("udid"): print(h["udid"]+"\t"+d.get("deviceProperties",{}).get("name","iPhone"))' "$J"); rm -f "$J"
  [ -n "$LIST" ] || die "connect your iPhone by cable, unlock it, tap Trust and turn on Developer Mode."
  echo "$LIST" | cut -f2 | nl; N=1; [ "$(echo "$LIST" | wc -l)" -eq 1 ] || read -r -p "Which one? Type its number: " N
  UDID=$(echo "$LIST" | sed -n "${N}p" | cut -f1); [ -n "$UDID" ] || die "no such phone."
  say "3. The folder with your signed apps"
  read -r -p "Drag the folder here and press Return (or just Return for ~/Signed Apps): " FOLDER
  FOLDER=$(printf '%s' "$FOLDER" | sed -E "s/^ *['\"]?//; s/['\"]? *$//; s/\\\\(.)/\\1/g"); FOLDER="${FOLDER:-$HOME/Signed Apps}"; mkdir -p "$FOLDER"
  APP="com.$(echo "$TEAM" | tr 'A-Z' 'a-z').duoinstaller"
  (umask 077; declare -p ID NAME TEAM UDID FOLDER APP > "$L/setup.env")
fi
say "Making your private certificates"
if [ -f "$L/phone.p12" ] && [ "$(cat "$L/host.txt" 2>/dev/null)" = "$HOST" ]; then echo "Already made."; else tools/make-certs.sh "$L" "$HOST" >/dev/null 2>&1 || die "couldn't make the certificates."; NEWCERT=1; fi
python3 -I -c 'import json,sys; json.dump(dict(device=sys.argv[2],phoneApp=sys.argv[3],folder=sys.argv[4],blocked=[]),open(sys.argv[1],"w"))' "$L/config.json" "$UDID" "$APP" "$FOLDER"
say "Building (about a minute)"
B="$L/build"; mkdir -p "$B"
build(){ xcodebuild "$@" >"$B/log.txt" 2>&1 || { grep -E 'error:' "$B/log.txt" | sort -u | head; die "the build failed. Full log: $B/log.txt"; }; }
build -project mac/DuoInstallerHelper.xcodeproj -scheme DuoInstallerHelper -configuration Release -derivedDataPath "$B/mac" PRODUCT_BUNDLE_IDENTIFIER="$APP.helper" CODE_SIGNING_ALLOWED=NO build
P=(-project phone/DuoInstaller.xcodeproj -scheme DuoInstaller -configuration Release -destination generic/platform=iOS -derivedDataPath "$B/phone" PRODUCT_BUNDLE_IDENTIFIER="$APP")
if [ -n "$ONLY" ]; then build "${P[@]}" CODE_SIGNING_ALLOWED=NO build; say "Both apps build."; exit; fi
build "${P[@]}" DEVELOPMENT_TEAM="$TEAM" -allowProvisioningUpdates build
say "Installing"
H="/Applications/Duo Installer Helper.app"; NEW="$B/mac/Build/Products/Release/Duo Installer Helper.app"; codesign -f -s "$ID" "$NEW" 2>/dev/null
! pgrep -x "Duo Installer Helper" >/dev/null || die "quit Duo Installer Helper, then run this again."
if [ -e "$H" ]; then rm -rf "$L/previous-helper"; mkdir -p "$L/previous-helper"; mv "$H" "$L/previous-helper/"; fi
ditto "$NEW" "$H"
xcrun devicectl device install app --device "$UDID" "$B/phone/Build/Products/Release-iphoneos/DuoInstaller.app" >/dev/null || die "couldn't reach your iPhone. Unlock it, connect the cable and run this again."
if [ -n "${NEWCERT:-}" ]; then
  if security cms -S -N "$NAME" -i "$L/DuoInstaller-trust.mobileconfig" -o "$L/trust-signed.mobileconfig" && xcrun devicectl device profile install --device "$UDID" "$L/trust-signed.mobileconfig" --type configuration >/dev/null; then echo "The certificate is waiting in Settings on your iPhone."
  else echo "Send local/ca.cer to your iPhone with AirDrop and tap it."; open -R "$L/ca.cer"; fi
fi
open "$H"
say "Almost done. Three things only you can do:"
cat <<'T'
 1. On your Mac, in Duo Installer Helper, click Pair My Phone.
 2. On your iPhone: Settings > General > VPN & Device Management > Duo Installer > Install (within a few minutes).
 3. On your iPhone: Settings > General > About > Certificate Trust Settings > turn on Duo Installer.
T
