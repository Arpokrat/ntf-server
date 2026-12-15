#!/usr/bin/env bash
# Writes the CA store the APNs client reads (/etc/ssl/cert.pem): exactly the two root certificates Apple names for
# connections to APNs, each checked against its SHA-256 fingerprint before anything is written.
#
#   apns-ca-store.sh <AAA Certificate Services file> <USERTrust RSA Certification Authority file> [<output>]
#
# The two files are the certificates downloaded from the addresses on Apple's page (deploy/README.md, "APNs CA
# store"), in PEM or DER. <output> defaults to /etc/ssl/cert.pem and is not replaced if it exists. Needs openssl.
set -euo pipefail

aaa_sha256=d7a7a0fb5d7e2731d771e9484ebcdef71d5f0c3e0a2948782bc83ee0ea699ef4
aaa_subject='C=GB, ST=Greater Manchester, L=Salford, O=Comodo CA Limited, CN=AAA Certificate Services'
usertrust_sha256=e793c9b02fd8aa13e21c31228accb08119643b749c898964b1746d46c3d4cbd2
usertrust_subject='C=US, ST=New Jersey, L=Jersey City, O=The USERTRUST Network, CN=USERTrust RSA Certification Authority'

aaa_in="${1:?AAA Certificate Services file}"
usertrust_in="${2:?USERTrust RSA Certification Authority file}"
out="${3:-/etc/ssl/cert.pem}"

fail() { echo "apns-ca-store: $*" >&2; exit 1; }

[ -e "$out" ] && fail "$out exists; move it away after checking what reads it, then run again"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# One certificate per file, in PEM or DER, written out as PEM; its DER SHA-256 and subject must be the expected ones.
take() {
  local in="$1" sha256="$2" subject="$3" name="$4" n got
  if grep -q -- '-----BEGIN CERTIFICATE-----' "$in"; then
    n="$(grep -c -- '-----BEGIN CERTIFICATE-----' "$in")"
    [ "$n" = 1 ] || fail "$in holds $n certificates, expected one ($name)"
    openssl x509 -in "$in" -outform PEM -out "$work/$name.pem" 2>/dev/null || fail "$in is not a certificate ($name)"
  else
    openssl x509 -inform DER -in "$in" -outform PEM -out "$work/$name.pem" 2>/dev/null || fail "$in is not a certificate ($name)"
  fi
  got="$(openssl x509 -in "$work/$name.pem" -outform DER | sha256sum | cut -d' ' -f1)"
  [ "$got" = "$sha256" ] || fail "$in has SHA-256 $got, expected $sha256 ($name)"
  got="$(openssl x509 -in "$work/$name.pem" -noout -subject -nameopt compat,sep_comma_plus_space | sed 's/^subject=//')"
  [ "$got" = "$subject" ] || fail "$in has subject '$got', expected '$subject' ($name)"
  echo "ok: $name, SHA-256 $sha256"
}

take "$aaa_in" "$aaa_sha256" "$aaa_subject" aaa
take "$usertrust_in" "$usertrust_sha256" "$usertrust_subject" usertrust
cat "$work/aaa.pem" "$work/usertrust.pem" > "$work/store.pem"

n="$(openssl storeutl -noout -certs "$work/store.pem" | sed -n 's/^Total found: //p')"
[ "$n" = 2 ] || fail "the store holds $n certificates, expected 2"

install -m 0644 "$work/store.pem" "$out"
echo "written: $out (2 certificates, SHA-256 of the file $(sha256sum "$out" | cut -d' ' -f1))"
