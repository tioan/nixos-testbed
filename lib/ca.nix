# A throwaway test CA and one server certificate for every name of the test
# bed (*.testbed.test). Generated at build time, so the private keys end up
# in the world-readable Nix store: test use only, nothing here is a secret.
#
# Outputs:
#   ca.crt            the CA certificate (PEM)
#   server.crt/.key   leaf for the proxy (PEM, EC P-256)
#   truststore.p12    the CA as a PKCS#12 trust store for the JVM
#                     (password "changeit", the JVM's default)
{
  runCommand,
  openssl,
  domain ? "testbed.test",
}:
runCommand "testbed-ca" { nativeBuildInputs = [ openssl ]; } ''
  mkdir -p $out
  cd $out
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -days 3650 -subj "/CN=testbed test CA" -keyout ca.key -out ca.crt \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -subj "/CN=*.${domain}" -keyout server.key -out server.csr
  printf 'subjectAltName=DNS:%s,DNS:*.%s\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' \
    '${domain}' '${domain}' > server.ext
  openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
    -days 3650 -extfile server.ext -out server.crt
  openssl pkcs12 -export -nokeys -in ca.crt -out truststore.p12 \
    -passout pass:changeit -jdktrust anyExtendedKeyUsage
  rm server.csr server.ext ca.srl
  chmod 0444 *.key
''
