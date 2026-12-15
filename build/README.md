# Building ntf-server 7.0.1 with the Arpokrat patches

Scripts (bash; run from anywhere; everything stays under the folder that holds `build/`, `NTF_ROOT`):

| Script | Does |
|---|---|
| `env.sh` | pinned versions and paths, sourced by the others |
| `toolchain.sh` | installs ghcup 0.2.7.0, GHC 9.6.3 (the `ubuntu20_04` bindist upstream's release image uses) and cabal-install 3.14.1.1 under `toolchain/`, every download checked against a SHA-256; then writes cabal's configuration (Hackage over HTTPS) and fetches Hackage's index (`cabal update`), which `build.sh` needs |
| `libpq.sh` | unpacks a pinned PostgreSQL 16.16 binary archive into `toolchain/postgresql/` (its `pg_config`, headers and `libpq.so` for the link; its server for the tests) |
| `build.sh unpatched\|patched <out>` | fresh clone at `27a37387…`, optional `git am` of the series `../patches/0*.patch` with committer `Arpokrat <dev@arpokrat.com>` and committer date = author date (the resulting commit is checked against `PATCHED_COMMIT`), `cabal.project.freeze` copied in, sources fetched, then an **offline** compile in a bubblewrap box with fixed paths under `/srv/ntf`, under `flock ~/.arpokrat-locks/build.lock` and `nice -n 10`; then `strip` and SHA-256 |
| `test.sh <work-dir> <hspec args>` | runs upstream's test binary from a build, offline, with a throwaway PostgreSQL cluster; the box has its own `/etc/ssl` whose `cert.pem` is the tree's `tests/fixtures/apns_roots.pem` (Apple's two roots), since the server does not start without a usable store |
| `smoke.sh <binary>` | `init` / `start` on loopback in a scratch directory that is deleted afterwards: refusals without `[APNS]` values and without the APNs key variables, then, with a throwaway P-256 key made by `openssl`, a refusal for each kind of unusable `/etc/ssl/cert.pem` (missing, empty, DER, key only, unreadable) and a start with a usable one, in the box's own `/etc/ssl` |
| `purge-test.sh <binary>` | `../deploy/database-setup.sql` and `../deploy/ntf-token-purge.sql` on a throwaway PostgreSQL cluster, offline; the schema is made by the server's own migrations (one start, with the instance's CA certificate as `/etc/ssl/cert.pem` in the box's own `/etc/ssl`); tokens of every status at and around each delay (`ACTIVE` at 179, 180 and 181 days among others), with `purge_active` absent, `off`, empty, invalid, then the value of the shipped `purge.env` files, which must be `on` |

Order: `toolchain.sh`, `libpq.sh`, then `build.sh patched out/ntf-server-x86_64`.

The build command is upstream's for its release binaries: `cabal build --enable-tests -fserver_postgres` (the
release `ntf-server` comes from that invocation; `.github/workflows/build.yml:180–194`, `:226–237`), then `strip`.

Host requirements: x86-64 Linux with `bash`, `git`, `curl`, `bwrap` (bubblewrap), `flock`, `openssl` (for `init`, the tests
and the smoke run), a C toolchain (`gcc`,
`binutils`), and the headers of `libssl`, `libgmp`, `zlib`, `libnuma`, `libffi`. The hash depends on the host's C
compiler, binutils and system headers: it was produced on Debian 13 (gcc 14.2.0-19, binutils 2.44-3, glibc 2.41,
OpenSSL 3.5.7). Network is needed only for the fetch phase (github.com, codeload.github.com, the GitHub release-asset
host, downloads.haskell.org, hackage.haskell.org).
