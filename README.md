# Arpokrat notification server — source

This repository holds the source of the notification servers that the Arpokrat app uses for iOS push notifications,
and the recipe that builds their binary.

## What this is

The server is `ntf-server` from **simplexmq v7.0.1**, the open-source messaging server suite published by SimpleX
Chat (<https://github.com/simplex-chat/simplexmq>, tag `v7.0.1`, commit
`27a37387be98d9c7ec0e62373e125539675d0095`), with the following patches applied in this order (`patches/`):

| # | Patch | Author |
|---|---|---|
| 1 | The APNs topic and the Apple Team ID are read from `[APNS] topic` and `[APNS] team_id` of `ntf-server.ini`, with no default: the server does not start without them. The alert text of a message push is "New activity". Pushes are padded to 2 816 bytes, so that the largest one is 3 940 bytes, under the 4 096-byte limit of APNs. | Arpokrat |
| 2 | The APNs client validates the certificate and the host name of the APNs server (upstream commit `360f6b55`, released in v7.1.0). | SimpleX Chat, backported by Arpokrat |
| 3 | Push delivery resumes after an APNs error, and the APNs key is read before connecting (upstream commit `db1cf85e`, released in v7.1.0). | SimpleX Chat, backported by Arpokrat |
| 4 | The server does not start unless `APNS_KEY_FILE` names a readable EC P-256 private key in PEM and `APNS_KEY_ID` is set. | Arpokrat |
| 5 | The CA certificate made by `init` has the subject `CN = Arpokrat server CA, O = Arpokrat`. | Arpokrat |
| 6 | Test: no push is sent to an APNs server whose certificate comes from another CA or names another host. | Arpokrat |
| 7 | Test: no push is sent for a token deleted from the database while the server runs. | Arpokrat |
| 8 | Test: with a CA store holding Apple's two APNs roots (`tests/fixtures/apns_roots.pem`), the APNs client refuses a server whose certificate comes from another CA, and accepts it once that CA is added to the store. | Arpokrat |
| 9 | Test: a token deleted from the database while the server runs is registered again by its client and receives pushes again, without a restart. | Arpokrat |
| 10 | When the APNs CA store (`/etc/ssl/cert.pem`) is missing, unreadable or holds no certificate, the APNs client refuses to connect, logs one line naming the file at each attempt and sends no push until the file is fixed, instead of falling back to the system's CA store. | Arpokrat |
| 11 | At start, before it prints its banner, opens the database or listens, the server checks the APNs CA store (`/etc/ssl/cert.pem`) as the APNs client of patch 10 does. When the file is missing, unreadable or holds no certificate, the server writes one line naming the file and exits with status 1. | Arpokrat |
| 12 | A notification subscription that names a relay without a key hash, or a host name holding a null byte, is refused as a syntax error (upstream commit `e8aff94c`, released in v7.1.0). | SimpleX Chat, backported by Arpokrat |
| 13 | At start, the server prints the database schema instead of the database connection string, and it saves its statistics before it closes the database (the notification server's part of upstream commit `71179c4d`, released in v7.1.0). | SimpleX Chat, backported by Arpokrat |
| 14 | When the latest notices of a token (one per subscription, six at most) do not all fit the 2 816-byte padding, the message push carries the newest ones that fit, at least the newest one, instead of not being sent; the push keeps its size. A notice too long for the padding on its own still gives no push. | Arpokrat |
| 15 | Ringing. A verified registration can be given its PushKit token (`TRNG`, signed by the registration's key; `RTKN` reads it back), and a queue can be subscribed as a ring subscription (`RNEW`, `SNEW`'s body; a queue is one kind or the other). A notice on a ring subscription gives one VoIP push to the PushKit token, never a message push: `apns-push-type: voip`, topic `<topic>.voip`, `apns-expiration: 0`, 3 860 bytes, the ring queue's notice alone in a box padded as a message push. A ring is stored nowhere, counted in no statistic and given no log line of its own (a failing APNs connection is still logged, without identifiers); at most 3 a minute and 20 an hour per ring subscription, 10 a minute and 60 an hour per token, counted in memory. APNs' refusals of the PushKit token clear it, with the reason read back. Store migration `20261209_arpokrat_ring`. Servers without the patch answer both commands `CMD UNKNOWN`. | Arpokrat |
| 16 | Ringing, hardened. A ring reads its token and its subscription without a lock and writes nothing to the database, so it adds no record of its own to the write-ahead log; a message notice locks and writes as before. A ring is not pushed when it is more than 30 seconds old as it is about to be sent, nor sent again once its request may have been written (only a connection that could not be made is tried again), and the ring notices a relay hands over in the first 10 seconds of its session, while its subscriptions are being made again, or after a ring subscription is made are dropped. The token's limits never refuse a subscription's first ring of the hour, so contacts who ring without end cannot keep another from ringing; the per-subscription limits stay. The limiter's memory is swept every minute: no ring time is kept past an hour. APNs refusing the VoIP topic (`TopicDisallowed`) holds ringing for the whole APNs environment, read back as `INVALID,DISALLOWED` by every registration that has a PushKit token, instead of clearing each device's token; one ring an hour is let through, and the first one APNs accepts ends the hold. Database error lines no longer carry the key values of a violated constraint (a queue's identifier), and the line of a failing database while a refused PushKit token is cleared is the message path's. The PushKit token index is unique per provider (store migration `20261211_arpokrat_ring_unique`). | Arpokrat |
| 17 | Ringing: a relay's quiet window is no longer held open by other queues' subscriptions. The window that opens when a relay's subscriptions are to be made again (the server's start, a lost connection or service subscription) ends 10 seconds after the server's own batches are answered, or after the relay's connection or service subscription is made again; a subscription answer no longer extends it, so other users subscribing on the same relay cannot keep its rings from being pushed. Instead, the ring notices of each queue that a subscription answer names are dropped for the 10 seconds after that answer, and a failed subscription drops nothing. The first 10 seconds of a relay session stay quiet; the other rules of patch 16 are unchanged. | Arpokrat |

Nothing else of upstream's code is changed. The patches change the notification server and, for patches 2, 5 and 12,
code it shares with the other servers of the suite; only `ntf-server` is built and run by Arpokrat. Patches 6 to 9
change tests only.

`deploy/` holds deployment examples: the configuration of the two instances (production, for the App Store build
`com.arpokrat.app`, and test, for the build `com.arpokrat.app.dev`), the database setup, the CA store for APNs
(`apns-ca-store.sh`), the APNs keys each instance uses, the systemd unit that starts each instance
(`deploy/systemd/ntf.service`, `deploy/systemd/ntf_dev.service`), and the retention job that deletes dead, expired and
never-verified tokens, and verified tokens unused for 180 days, and the SQL that removes the store migrations of patches 15
and 16 before going back to a binary without them (`deploy/README.md`).

## What this repository holds

- the branch **`arpokrat-7.0.1`**: the complete source of the server, that is upstream's history up to the tag
  `v7.0.1` followed by the patches above as commits. Its head is the commit named in `build/PATCHED_COMMIT`, which the
  servers print at start;
- `patches/`: the same patches as files (`git format-patch`), with their SHA-256 in `patches/SHA256SUMS`;
- `build/`: the recipe that builds the binary (below);
- `deploy/`: the deployment examples;
- this `README.md` and `LICENSE`.

The source and the recipe are kept apart, because the recipe names the commit it builds: `README.md`, `LICENSE`,
`patches/`, `build/` and `deploy/` are on the default branch, the server's source is on `arpokrat-7.0.1`. Applying
`patches/` to upstream's tag gives exactly the head of `arpokrat-7.0.1`; `build.sh` checks it.

## Licence

simplexmq is licensed under the **GNU Affero General Public License, version 3** (AGPL-3.0); its text is in `LICENSE`.
Arpokrat's patches are released under the same licence. The copyright notices of upstream's files are unchanged.

## Building

The recipe is in `build/` (`build/README.md`). In short, on an x86-64 Linux host:

```sh
build/toolchain.sh        # GHC 9.6.3 and cabal-install 3.14.1.1, pinned and checked by SHA-256
build/libpq.sh            # PostgreSQL 16.16 client library and headers, pinned and checked by SHA-256
build/build.sh patched out/ntf-server-x86_64
```

`build.sh` clones simplexmq, checks out the tag's commit, applies `patches/` with `git am` under a fixed committer
(`Arpokrat <dev@arpokrat.com>`, committer date equal to author date) and checks that the result is the commit named in
`build/PATCHED_COMMIT`, which the binary embeds and prints at start. It then fetches the pinned dependencies
(`build/cabal.project.freeze`, upstream's `index-state` and pinned git dependencies) and compiles with no network
access, in a sandbox that maps the tree and the build directories to fixed paths.

Two builds from a clean state on the same host produced the same SHA-256. The hash also depends on the host's C
compiler, linker and system headers: the reference host is Debian 13 (gcc 14.2.0-19, binutils 2.44-3, glibc 2.41),
and a host with other versions produces another hash. The commit, the dependency versions and the toolchain are the
same on every host. The reference binary's SHA-256 is given below.

Upstream's tests of the notification server run with `build/test.sh` against a throwaway PostgreSQL cluster.

### Rebuilding the published binary

The binary Arpokrat runs is the one `build.sh patched` produces from this repository's recipe. To rebuild it and
compare:

1. On an x86-64 Debian 13 host with the packages listed in `build/README.md`, check out the default branch.
2. Run `build/toolchain.sh`, `build/libpq.sh`, then `build/build.sh patched out/ntf-server-x86_64`. The build clones
   upstream's simplexmq (`SIMPLEXMQ_REPO` may name this repository instead: its branch `arpokrat-7.0.1` holds the tag's
   commit; the submodules `cbits/blst` and `cbits/libbbs` still come from their own repositories), applies `patches/`
   and stops unless the result is `build/PATCHED_COMMIT`.
3. Compare `sha256sum out/ntf-server-x86_64` with the reference SHA-256 of the binary built from the current recipe
   on the reference host: `0d1dce73d33fdf82989a0d86f059799793d45e0fc2329f890eb16bea0752ab18` (commit `e0fa29b8af5111f8897427a5563f9f6e1529902b`; the previous
   recipes gave `e4e44ee0d2ab23e66a9e81ef47c53c53b4d1d8de112311fcca4bed382e0cc80e` for commit
   `315cfbefb072878b6c9ee4f9b4c4019d673d44f5`, patches 1 to 16, `1e15d4176fbd9f23e43625ece261ad8e7a7b4e2bee472b5132c7eb7e692ab48e` for commit
   `7e4675643e21b4fb910b305492a62c108979fc47`, patches 1 to 14, and `46d8e24bb3ac69467ee3aa729f20cf50fc1b8f57aa167e05080bd6f5b04f798d`
   for commit `6427904f5c219a9c121feadcbd088785f22395ca`, patches 1 to 13). On a host with other versions of the C compiler, linker or system headers than those
   named above, the hash differs; the source commit, the dependency versions and the toolchain do not.

Without rebuilding, `ntf-server --version` and the start banner print the version and the first seven characters of
the commit, which `build/PATCHED_COMMIT` names in full.

## Source of the running servers

This repository, <https://github.com/Arpokrat/ntf-server>, is where Arpokrat offers the source of its running
notification servers to their users, as section 13 of the AGPL-3.0 asks.

Each server prints its version and the first seven characters of its commit when it starts (`SMP notifications server
v7.0.1.0 / <commit>`). That commit is the head of the branch built from `patches/`; the table below names the commit
each instance runs.

| Instance | App build | Commit |
|---|---|---|
| production | `com.arpokrat.app` | `e0fa29b8af5111f8897427a5563f9f6e1529902b` (patches 1 to 17, tag `arpokrat-7.0.1-17`), since the date of this line's commit; before it `315cfbefb072878b6c9ee4f9b4c4019d673d44f5` (patches 1 to 16, tag `arpokrat-7.0.1-16`), from 2026-12-12 21:25 UTC |
| test | `com.arpokrat.app.dev` | none running |

When a server is updated, the commit it runs is added here before it starts.

## Following upstream

These servers are simplexmq 7.0.1 plus the patches above; upstream's fixes reach them only when someone reads them.

**Who and when.** Arpokrat's Infrastructure runs this routine **once a month**, and **whenever upstream publishes a
release** (a new tag `v*`). Each run ends with a dated note, kept in Infrastructure's follow-up file
(`docs/NTF-SUIVI-AMONT.md` of its kit): the newest upstream tag read, the advisories seen, the commits read, and the
decision (nothing to do, a patch to re-check, or a new build).

**1. New releases.** Upstream marks its releases, v7.0.1 and v7.1.0 included, as pre-releases on GitHub, so a "latest
release" view shows none; its `CHANGELOG.md` lags its releases (at v7.0.1 its newest entry is 6.5.1). List the tags
and the release feed instead:

```sh
git ls-remote --tags --refs https://github.com/simplex-chat/simplexmq 'v*' | sed 's#.*refs/tags/##' | sort -V | tail
curl -fsS https://github.com/simplex-chat/simplexmq/releases.atom | grep -o '<title>[^<]*</title>' | head
```

On 2026-12-04 the newest tag was still `v7.1.0` (`fdbcb24d86460977382e1237591cd505c3b37fa1`, released 2026-11-14).

**2. Advisories.**

```sh
curl -fsS -H 'Accept: application/vnd.github+json' \
  https://api.github.com/repos/simplex-chat/simplexmq/security-advisories | jq length
```

None was published on 2026-11-26 nor on 2026-12-01, although upstream fixed the APNs client's missing certificate
check (patch 2) in that period without one. The advisories alone are not enough: read the commits.

**3. Upstream commits that reach `ntf-server`.** In a clone of upstream's repository, from the tag the branch is
built on (`v7.0.1`; or, once a run has read a newer tag, that tag):

```sh
git fetch --tags origin master
P="src/Simplex/Messaging/Notifications apps/ntf-server
   src/Simplex/Messaging/Transport src/Simplex/Messaging/Agent/Store/Postgres.hs src/Simplex/Messaging/Agent/Store/Postgres
   src/Simplex/Messaging/Server/CLI.hs src/Simplex/Messaging/Client.hs src/Simplex/Messaging/Client
   src/Simplex/Messaging/Protocol.hs src/Simplex/Messaging/Crypto.hs src/Simplex/Messaging/Agent/RetryInterval.hs
   simplexmq.cabal cabal.project"
git log --no-merges --format='%h %cs %s' <tag read last>..<new tag> -- $P     # released since the last run
git log --no-merges --format='%h %cs %s' <new tag>..origin/master -- $P       # fixed upstream, not released yet
```

Read these paths first:
- **the notification server**: `src/Simplex/Messaging/Notifications/Server.hs`, `Notifications/Server/Main.hs`,
  `Notifications/Server/Env.hs`, `Notifications/Protocol.hs`, `Notifications/Transport.hs`, `apps/ntf-server/`;
- **the APNs client**: `Notifications/Server/Push/APNS.hs`, `src/Simplex/Messaging/Transport/HTTP2/Client.hs`, and the
  TLS validation and host parsing in `src/Simplex/Messaging/Transport/Client.hs`;
- **the store**: `Notifications/Server/Store/` (`Postgres.hs`, `Migrations.hs`, `ntf_server_schema.sql`) and the
  database layer `src/Simplex/Messaging/Agent/Store/Postgres.hs` with `Agent/Store/Postgres/`.

The rest of `$P` is code the server also runs (transport, the SMP client it subscribes with, the certificate made by
`init`, cryptography, retries) and the build files. Look for security fixes, changes to the APNs client, the push
payload, the database schema and its migrations, and the INI options. Whether upstream still falls back to the system
CA store: `git show <new tag>:src/Simplex/Messaging/Notifications/Server/Push/APNS.hs | grep -n getSystemCertificateStore`
(v7.1.0 still does).

**4. Dependencies.** The Haskell security advisory database against the packages and versions of
`build/cabal.project.freeze`:

```sh
git clone --depth 1 https://github.com/haskell/security-advisories hsec
sed -n 's/^.*any\.\([A-Za-z0-9-]*\) ==\([0-9.]*\).*$/\1 \2/p' build/cabal.project.freeze |
  while read -r p v; do [ -d "hsec/advisories/hackage/$p" ] && echo "$p $v: $(ls "hsec/advisories/hackage/$p")"; done
```

A package listed there is not necessarily affected: compare its version with each advisory's `introduced` and
`fixed`, then check whether the server calls the affected function. The git dependencies of upstream's
`cabal.project` (`source-repository-package`) are not in the database: read their repositories' commits. On the
host, the security updates of the C libraries the binary links (`libcrypto`, `libpq`, `libz`, `libgmp`, glibc).

**5. At each new upstream release, re-check every patch against it:**

| Patch | What to re-check |
|---|---|
| 1 | whether upstream now reads the APNs topic and Team ID from the INI file, and whether the push payload, its alert text or its padding changed; re-run `Notifications push size` |
| 14 | how a message push is built from the token's latest notices (`apnsNotification`, `addTokenLastNtf`, `maxNtfs`): whether upstream still gives no push when they do not fit the padding; re-run `Notifications push size` |
| 15, 16, 17 | whether upstream now uses the command tags `TRNG`, `RNEW` or `RTKN`, adds a push type or a token kind, or changes `SNEW`, `addTokenLastNtf` (a ring must still read without a lock), `apnsRequest`, the push worker and its retries, the SMP client agent's events (`CAConnected`, `CASubscribed`, `CADisconnected`, the service events) or `sessionTs`, the store's error lines, or the token and subscription tables; whether it now logs or counts something per push that a ring would reach. **Store migrations:** an upstream migration named before `20261209_arpokrat_ring` or `20261211_arpokrat_ring_unique` stops the server on a database that has ours (the applied list must match the code's in order): rename ours to sort after upstream's, and before starting the rebased binary run `deploy/ntf-ring-rollback.sql` on each database (the cores attach and subscribe again). Re-run `Notifications push size`, `Notifications ring limits` and `Ring subscriptions` |
| 2, 3, 12 | upstream's own commits (`360f6b55`, `db1cf85e`, `e8aff94c`), released in v7.1.0: on a base of v7.1.0 or later, drop them after checking that upstream's code is what was backported |
| 13 | the notification server's part of upstream's `71179c4d`, released in v7.1.0: on a base of v7.1.0 or later, drop it after the same check |
| 4 | how the APNs key is read at start (`createAPNSPushClient`, the server's start) |
| 5 | the certificate that `init` makes (`Server/CLI.hs`) |
| 10, 11 | how the APNs client reads its CA store (`connectHTTPS2`, `caStoreFile`) and what the server does before it listens (`runNtfServerBlocking`): whether upstream still falls back to the system store, and whether it checks the store at start |
| 6–9 | tests only: re-run them, and adapt them to upstream's test helpers |
| `build/test.sh`, `build/smoke.sh`, `build/purge-test.sh` | they give their sandbox its own `/etc/ssl/cert.pem`, since the server does not start without it |
| `deploy/ntf-token-purge.sql` | the `tokens`, `subscriptions` and `last_notifications` tables, their triggers and migrations, the status texts and what `updated_at` records; re-run `build/purge-test.sh` |
| `deploy/*/ntf-server.ini` | new options and changed defaults (logs, statistics, control port, inactive clients) |
| `deploy/systemd/ntf.service`, `ntf_dev.service` | whether the server now writes a file, starts a program, or needs another socket family or system call: start each unit, check its journal for `SIGSYS`, `Permission denied` or `Read-only file system`, and send a test push |

**6. What makes a new build here.** Any of:
- an upstream **security** fix, released or not, to the notification server, the APNs client, the store, or the TLS,
  transport or SMP client code the server runs: it is backported as its own patch (as patches 2, 3, 12 and 13 were).
  Upstream's other fixes wait for the rebase: the branch moves to the first 7.1.x tag after 7.1.1, as its own batch
  with the full test selection (owner's decision of 2026-12-02);
- an advisory for a package of `build/cabal.project.freeze` at its frozen version, when the server calls the affected
  function;
- a change to APNs announced by Apple that needs code (a payload limit, a header, the connection). A change of Apple's
  root certificates needs no build: it changes `/etc/ssl/cert.pem` (`deploy/README.md`, "APNs CA store");
- a patch that no longer applies to the base the owner chooses to rebase on.

A security update of the host's C libraries needs no build: install it and restart both instances, since the binary
links them dynamically.

A new build is: the patch, two builds from a clean state (`build/build.sh`) with the same SHA-256, the tests
(`build/test.sh`), the purge test and the smoke run; then `build/PATCHED_COMMIT`, the reference SHA-256 above and the
table of running instances are updated, before an instance starts on it.

## Credits

Patches 0002, 0003 and 0012 are upstream simplexmq changes (pull requests #1998, #2020 and #2027 of
https://github.com/simplex-chat/simplexmq), backported to 7.0.1 as they were written by their authors.
All other patches are Arpokrat's.
