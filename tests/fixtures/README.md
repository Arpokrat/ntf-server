To generate fixtures:

(keep these instructions and *openssl_ca.conf* and *openssl_server.conf* files consistent with certificate generation on server)

```sh
# CA certificate (identity/offline)
openssl genpkey -algorithm ED448 -out ca.key
openssl req -new -x509 -days 999999 -config openssl_ca.conf -extensions v3 -key ca.key -out ca.crt

# Server certificate (online)
openssl genpkey -algorithm ED448 -out server.key
openssl req -new -config openssl_server.conf -reqexts v3 -key server.key -out server.csr
openssl x509 -req -days 999999 -extfile openssl_server.conf -extensions v3 -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out server.crt

# To pretty-print
openssl x509 -in ca.crt -text -noout
openssl req -in server.csr -text -noout
openssl x509 -in server.crt -text -noout
```

To compute fingerprint for tests:

```haskell
stack ghci
> import Data.X509.Validation (Fingerprint (..))
> Fingerprint fp <- loadFingerprint "tests/fixtures/ca.crt"
> strEncode fp
```

`apns_roots.pem` holds the two root certificates Apple names for connections to APNs ("Setting up a remote notification
server"), in PEM, in this order:

| Subject | SHA-256 of the DER certificate |
|---|---|
| `CN=AAA Certificate Services, O=Comodo CA Limited` | `d7a7a0fb5d7e2731d771e9484ebcdef71d5f0c3e0a2948782bc83ee0ea699ef4` |
| `CN=USERTrust RSA Certification Authority, O=The USERTRUST Network` | `e793c9b02fd8aa13e21c31228accb08119643b749c898964b1746d46c3d4cbd2` |

The bytes are those of Apple's trust store (`apple-oss-distributions/security_certificates`, tag
`security_certificates-55349.120.10`, `certificates/roots/<SHA-256>.cer`), converted with
`openssl x509 -inform DER -outform PEM`; Mozilla NSS's `certdata.txt` holds the same bytes.
