# Local TLS test peer

These are public test credentials, not product identity or trust material.

- `ca.der` is a private test CA certificate, not a machine trust-store entry.
- `server.pem` is signed by that CA and has only `DNS:localhost` in its SAN.
- `server.key` is the intentionally public server private key.
- Certificates use RSA-2048/SHA-256, serials 1 (CA) and 2 (server).
- Validity is 2026-12-18 through 2081-09-20; private-trust tests use a fixed
  certificate-validation time in 2027, without changing the system clock.
- The CA permits certificate signing; the leaf permits server authentication,
  digital signatures and key encipherment. The CA private key is not retained
  as a fixture.

`zig build test-mcp-live` requires an installed OpenSSL `s_server` supporting
`-accept HOST:PORT`, so the fixture listens only on loopback. macOS's bundled
LibreSSL does not support that syntax. Select an installed OpenSSL when needed:

```sh
zig build test-mcp-live -Dtest-openssl=/path/to/openssl
```

Zig supplies plaintext responses through its pipes and owns cleanup. OpenSSL
is neither fetched nor linked into m8, and certificates are not generated at
test time. Ordinary unit/I/O tests do not need OpenSSL.
