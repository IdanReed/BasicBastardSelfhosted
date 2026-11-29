#!/usr/bin/env bash
# The proxy's certificate: a one-shot CA, one leaf for reMarkable's cloud
# names, and the CA's private key destroyed before this exits — so nothing,
# including this machine, can mint another certificate the tablet trusts.
#
#   mkcerts.sh <empty-dir>   writes ca.crt, proxy.key, proxy.crt, proxy.bundle.crt
#
# The CA is name-constrained to the three cloud domains, so even a leaked CA
# key could not vouch for anything else. The SANs are rmfakecloud-proxy's
# installer set. RSA 2048 and 10 years, as upstream: the tablet's TLS stack is
# known to take them, and renewing means running this again (bootstrap.sh
# proxy) since the CA key no longer exists.
set -euo pipefail

out=${1:?usage: mkcerts.sh <empty-dir>}
[[ -d $out && -z $(ls -A "$out") ]] || {
	echo "mkcerts.sh: $out must be an existing empty directory" >&2
	exit 1
}
umask 077
cd "$out"

cat >ca.cnf <<'EOF'
[ req ]
prompt = no
distinguished_name = dn
x509_extensions = ca
[ dn ]
CN = rm-lockdown proxy CA (key destroyed after signing)
[ ca ]
basicConstraints = critical, CA:TRUE, pathlen:0
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
nameConstraints = critical, permitted;DNS:appspot.com, permitted;DNS:remarkable.com, permitted;DNS:remarkable.engineering
EOF

cat >leaf.cnf <<'EOF'
[ req ]
prompt = no
distinguished_name = dn
[ dn ]
CN = *.appspot.com
[ leaf ]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
subjectAltName = @san
[ san ]
DNS.1 = *.appspot.com
DNS.2 = *.remarkable.com
DNS.3 = *.cloud.remarkable.com
DNS.4 = *.cloud.remarkable.engineering
DNS.5 = *.internal.cloud.remarkable.com
DNS.6 = *.tectonic.remarkable.com
DNS.7 = *.ping.remarkable.com
DNS.8 = *.internal.tctn.cloud.remarkable.com
EOF

openssl req -x509 -new -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 3650 -sha256 -config ca.cnf 2>/dev/null
openssl req -new -newkey rsa:2048 -nodes -keyout proxy.key -out proxy.csr -config leaf.cnf 2>/dev/null
openssl x509 -req -in proxy.csr -CA ca.crt -CAkey ca.key -set_serial "0x$(openssl rand -hex 16)" \
	-out proxy.crt -days 3650 -sha256 -extfile leaf.cnf -extensions leaf 2>/dev/null

if command -v shred >/dev/null; then shred -u ca.key; else rm -f ca.key; fi
rm -f proxy.csr ca.cnf leaf.cnf
cat proxy.crt ca.crt >proxy.bundle.crt

openssl verify -CAfile ca.crt proxy.crt >/dev/null
[[ ! -e ca.key ]]
echo "mkcerts.sh: wrote ca.crt proxy.key proxy.crt proxy.bundle.crt; CA key destroyed" >&2
