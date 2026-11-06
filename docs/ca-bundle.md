# iOS CA bundle

Turso's Rust sync connector calls `with_native_roots()` and panics if rustls cannot load any native roots. On iOS, the system/keychain root probe can fail before the first sync request. For `MIX_TARGET=ios` and `MIX_TARGET=android`, TursoEx reads the packaged `priv/native/cacert.pem`, verifies its SHA-256 and PEM certificates, and passes the PEM contents as an explicit NIF argument. Rust builds a Rustls `RootCertStore` from those bytes before opening the sync worker. A caller-provided `SSL_CERT_FILE` takes precedence and is read and validated the same way. TursoEx does not mutate the process-global environment. Missing, malformed, or checksum-mismatched packaged roots return a `TursoEx.Error` before Rust starts the sync worker.

The file is the curl project's Mozilla CA Certificate Store extract, downloaded from <https://curl.se/ca/cacert.pem>. The published checksum is at <https://curl.se/ca/cacert.pem.sha256>; the bundle included here has SHA-256 `a41b5d356aea97a529fe27e0f7316d2f9d946d75927476cf9cf1b90637d00505` and upstream date 2026-09-25. It is distributed under MPL-2.0. See [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md).

## Update procedure

1. Review the curl [CA Extract page](https://curl.se/docs/caextract.html), its Mozilla source revision, license, and conversion caveats.
2. Download `https://curl.se/ca/cacert.pem` and its `.sha256` file. Verify the downloaded bytes against the published SHA-256 before replacing `priv/native/cacert.pem`.
3. Update the pinned SHA-256 in `lib/turso_ex/root_certificates.ex` to the verified file digest. Keep the package metadata and this note's date/digest aligned.
4. Run `scripts/update-checksums.sh`, `scripts/check-native.sh`, the CA certificate tests for host and `MIX_TARGET=ios`, and `mix hex.build --unpack`. Confirm the unpacked Hex tree contains `priv/native/cacert.pem` and its SHA-256 manifest entry.
5. Rebuild and smoke-test iOS and Android consumers with `SSL_CERT_FILE` unset. Confirm the NIF receives the packaged PEM bytes and verifies a loopback TLS endpoint. Do not replace TLS verification with an accept-all verifier.

The upstream PEM conversion omits CA name constraints. Review the extract format and upstream notices on every update; applications that need private or additional roots can supply their own PEM bundle through `SSL_CERT_FILE` before opening sync databases.
