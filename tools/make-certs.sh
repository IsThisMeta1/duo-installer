#!/bin/bash
# New private certificates: a CA limited to "localhost" and this Mac's .local name, one certificate for the phone app, one for the helper.
# The CA key is deleted, so nobody can make more. Needs the profile trusted on the phone and both apps rebuilt.
set -euo pipefail; umask 077
OUT="${1:?folder}"; H="${2:?mac.local name}"; W=$(mktemp -d); trap 'rm -rf "$W"' EXIT; cd "$W"
openssl ecparam -genkey -name prime256v1 -noout -out ca.key
printf '[v]\nbasicConstraints=critical,CA:TRUE,pathlen:0\nkeyUsage=critical,keyCertSign\nsubjectKeyIdentifier=hash\nnameConstraints=critical,permitted;DNS:localhost,permitted;DNS:%s\n[dn]\n[req]\ndistinguished_name=dn\n' "$H" > ca.cnf
openssl req -x509 -new -key ca.key -sha256 -days 820 -subj "/CN=Duo Installer (this phone and Mac)" -config ca.cnf -extensions v -out ca.pem
for n in localhost "$H"; do f=phone; [ "$n" = localhost ] || f=mac
  openssl ecparam -genkey -name prime256v1 -noout -out $f.key
  openssl req -new -key $f.key -subj "/CN=$n" -out $f.csr
  printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:%s\nauthorityKeyIdentifier=keyid\n' "$n" > $f.ext
  openssl x509 -req -in $f.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 800 -sha256 -extfile $f.ext -out $f.pem
  openssl verify -CAfile ca.pem $f.pem
  openssl pkcs12 -export -legacy -inkey $f.key -in $f.pem -passout pass:duo -out "$OUT/$f.p12" 2>/dev/null || openssl pkcs12 -export -inkey $f.key -in $f.pem -passout pass:duo -out "$OUT/$f.p12"   # Apple's own openssl has no -legacy
done
echo "$H" > "$OUT/host.txt"; openssl x509 -in ca.pem -outform der -out "$OUT/ca.cer"
python3 -I - "$OUT" <<'P'
import plistlib,sys,uuid
o=sys.argv[1]; d=open(o+'/ca.cer','rb').read(); i='duoinstaller.trust.'+str(uuid.uuid4())
p=dict(PayloadType='Configuration',PayloadVersion=1,PayloadIdentifier=i,PayloadUUID=str(uuid.uuid4()).upper(),PayloadDisplayName='Duo Installer (this phone and Mac)',
 PayloadDescription='Lets iOS accept Duo Installer on this phone and the helper on your Mac. It works for no other address.',
 PayloadContent=[dict(PayloadType='com.apple.security.root',PayloadVersion=1,PayloadIdentifier=i+'.root',PayloadUUID=str(uuid.uuid4()).upper(),PayloadDisplayName='Duo Installer (this phone and Mac)',PayloadContent=d)])
plistlib.dump(p,open(o+'/DuoInstaller-trust.mobileconfig','wb'))
P
