#!/bin/bash
# Creates a self-signed code-signing certificate, "Retarget Local Signing", in
# your login keychain. scripts/build-apps.sh signs with it when it is there, so
# macOS keeps the apps' permissions (Local Network, Screen Recording,
# Accessibility) when you install a new build. Without it the apps are ad-hoc
# signed, and those permissions must be granted again after every new build.
#
# What it changes: adds one certificate and its private key to your login
# keychain. It is not marked as trusted anywhere and needs no admin password.
# The first build that uses it may ask once to let codesign use the key
# ("Always Allow").
#
# The private key is created in a private temporary folder, imported, and the
# folder is deleted; it is never written anywhere else.
#
# To remove it: Keychain Access, search "Retarget Local Signing", delete the
# certificate and its key. Or:
#   security delete-identity -c "Retarget Local Signing"
set -euo pipefail

name="Retarget Local Signing"
keychain="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -p codesigning "$keychain" | grep -q "\"$name\""; then
    echo "\"$name\" already exists; nothing to do"
    exit 0
fi

# A new certificate is a new identity to macOS: apps already given out keep
# their permissions only with the certificate they were signed with.
echo "No \"$name\" certificate in your login keychain."
echo "If you made one on another Mac and kept a backup (.p12), import that instead:"
echo "apps you have already given out keep their permissions only with the same certificate."
if [[ ! -t 0 ]]; then
    echo "not run from a terminal, so not asking; nothing created" >&2
    exit 1
fi
read -r -p "Create a new certificate? [y/N] " answer || answer=""  # Ctrl-D: no
if [[ $answer != [yY] && $answer != [yY][eE][sS] ]]; then
    echo "nothing created"
    exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cat > "$work/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $name
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

# Valid for 10 years. Code signatures stay usable after that, but new
# builds would need a new certificate, and with it new permissions once.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$work/cert.cnf" \
    -keyout "$work/key.pem" -out "$work/cert.pem" 2> /dev/null

# The password only protects the temporary .p12 file on its way into the keychain.
password=$(/usr/bin/openssl rand -hex 16)
/usr/bin/openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" \
    -out "$work/identity.p12" -passout "pass:$password"
security import "$work/identity.p12" -k "$keychain" -P "$password" -T /usr/bin/codesign > /dev/null

echo "created \"$name\":"
security find-identity -p codesigning "$keychain" | grep "\"$name\""
