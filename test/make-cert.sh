#!/bin/sh
# Make the self-signed TEST certificate (certs/server.crt + git-ignored certs/server.key).
# Named-curve EC (P-256): Java/Android refuse keys written with explicit curve parameters.
set -eu
cd "$(dirname "$0")/.."
OSSL=${OPENSSL:-openssl}
"$OSSL" version | grep -q '^OpenSSL 3' || { echo "needs OpenSSL 3 (set OPENSSL=/path/to/openssl)"; exit 2; }
CNF=$(mktemp)
trap 'rm -f "$CNF"' EXIT
cat > "$CNF" <<'CNF'
[req]
distinguished_name = dn
[dn]
[v3]
subjectAltName = DNS:mqtt.local.test,DNS:camp-mqtt.local.test,DNS:localhost,IP:127.0.0.1
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
CNF
umask 077
"$OSSL" genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -pkeyopt ec_param_enc:named_curve -out certs/server.key
"$OSSL" req -x509 -new -key certs/server.key -days 450 -subj /CN=mqtt.local.test -config "$CNF" -extensions v3 -out certs/server.crt
chmod 644 certs/server.crt
"$OSSL" x509 -in certs/server.crt -noout -enddate
