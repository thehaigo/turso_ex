# Third-party notices

## Ecto SQL query compiler and adapter helpers

The following files contain adaptations of code from [`gsmlg-dev/concord/apps/ex_turso`](https://github.com/gsmlg-dev/concord/tree/main/apps/ex_turso):

- `lib/turso_ex/ecto.ex`
- `lib/turso_ex/ecto_connection.ex`
- `lib/turso_ex/ecto_codec.ex`
- `lib/turso_ex/ecto_data_type.ex`

The source repository declares the MIT License. Copyright (c) 2025 gsmlg-dev. The adaptations are limited to the Ecto SQL dialect, type codec, and adapter scaffolding. The database engine and sync implementation in this package use the official Rust `turso` crate.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

## Turso sync engine 0.8.2

`native/turso_ex/vendor/turso_sync_engine` vendors the `turso_sync_engine` 0.8.2 crate from the official Turso repository at <https://github.com/tursodatabase/turso>. The crate declares the MIT License. This vendored copy contains a narrowly scoped legacy `users.uuid` schema-replay compatibility change; unrelated upstream replay behavior remains unchanged.

## Mozilla CA Certificate Store bundle

`priv/native/cacert.pem` is the Mozilla CA Certificate Store PEM bundle distributed by the curl project at <https://curl.se/ca/>. The bundle is available under the Mozilla Public License 2.0; see <https://www.mozilla.org/en-US/MPL/2.0/>. The upstream extract page and checksum are <https://curl.se/docs/caextract.html> and <https://curl.se/ca/cacert.pem.sha256>.

This package uses the bundle as public CA roots for iOS sync when the application has not set `SSL_CERT_FILE`. Applications may set `SSL_CERT_FILE` to a different PEM bundle before opening a sync database. The curl extract notes that its conversion omits CA name constraints; review that limitation when updating or using this bundle.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
