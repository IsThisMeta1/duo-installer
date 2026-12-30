#!/bin/bash
# Makes a signed copy of an unsigned IPA. The original is not changed.
# Usage: sign-ipa.sh <unsigned.ipa> <profile.mobileprovision> <signed.ipa>
set -euo pipefail
IN="${1:?usage: sign-ipa.sh <unsigned.ipa> <profile> <signed.ipa>}"; PROF="${2:?profile}"; OUT="${3:?output}"
# Uses the certificate that is both in the profile and in your keychain. SIGN_ID=<SHA-1> picks another.
ID="${SIGN_ID:-$(python3 -I - "$PROF" <<'P'
import hashlib,plistlib,subprocess,sys
p=plistlib.loads(subprocess.run(['security','cms','-D','-i',sys.argv[1]],capture_output=True,check=True).stdout)
have=subprocess.run(['security','find-identity','-v','-p','codesigning'],capture_output=True,text=True).stdout
print(next((h for h in (hashlib.sha1(c).hexdigest().upper() for c in p['DeveloperCertificates']) if h in have),''))
P
)}"
[ -n "$ID" ] || { echo "None of your signing certificates is in this profile."; exit 1; }
[ ! -e "$OUT" ] || { echo "already exists, not replacing: $OUT"; exit 1; }
W=$(mktemp -d); trap 'rm -rf "$W" "$OUT.part.zip"' EXIT           # internal disk: signing on exFAT/USB can fail
unzip -q "$IN" -d "$W"; A=$(ls -d "$W"/Payload/*.app)
[ -z "${SET_BID:-}" ] || plutil -replace CFBundleIdentifier -string "$SET_BID" "$A/Info.plist"   # only for builds made with a placeholder ID
BID=$(plutil -extract CFBundleIdentifier raw "$A/Info.plist")
security cms -D -i "$PROF" > "$W/p.plist"
python3 -I - "$W/p.plist" "$BID" "$ID" "$W/ent.plist" <<'P'
import plistlib,sys,hashlib,datetime
p=plistlib.load(open(sys.argv[1],'rb')); bid,cid=sys.argv[2:4]; e=dict(p['Entitlements'])
team,app=e['application-identifier'].split('.',1)
if not (app==bid or (app.endswith('*') and bid.startswith(app[:-1]))): sys.exit(f'profile is for {app}, the app is {bid}')
if p['ExpirationDate']<datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None): sys.exit('profile has expired')
if cid not in [hashlib.sha1(c).hexdigest().upper() for c in p['DeveloperCertificates']]: sys.exit('certificate is not in the profile')
e['application-identifier']=f'{team}.{bid}'
plistlib.dump(e,open(sys.argv[4],'wb'))
P
cp "$PROF" "$A/embedded.mobileprovision"
find "$A" \( -name '*.framework' -o -name '*.dylib' \) -print0 | while IFS= read -r -d '' f; do codesign -f -s "$ID" "$f"; done
codesign -f -s "$ID" --entitlements "$W/ent.plist" "$A"; codesign --verify --strict "$A"
mkdir -p "$(dirname "$OUT")"; rm -f "$OUT.part.zip"
T="$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT").part.zip"
(cd "$W" && zip -qry -1 "$T" Payload); mv "$T" "$OUT"
echo "signed: $OUT ($(du -h "$OUT" | cut -f1 | tr -d ' '))"
