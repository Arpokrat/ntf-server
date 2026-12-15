# Deployment examples

Two instances of `ntf-server` run side by side on the same host, because one instance sends every push with one APNs
topic and a push with the wrong topic makes APNs reject the device token (the server then marks it invalid):

| | production | test |
|---|---|---|
| App build (APNs topic) | TestFlight and App Store, `com.arpokrat.app` | development, `com.arpokrat.app.dev` (sandbox) |
| Configuration | `production/ntf-server.ini` | `test/ntf-server.ini` |
| Port | 443 | 8443 |
| System user and database role | `ntf` | `ntf_dev` |
| Database | `ntf_server_store` | `ntf_server_store_dev` |
| Team ID | `F44QMZQ2H9` | `F44QMZQ2H9` |
| systemd unit | `systemd/ntf.service` | `systemd/ntf_dev.service` |
| Host directory (APNs key, `apns.env`, `purge.env`, `server/`) | `/etc/opt/arpokrat-ntf/ntf/` | `/etc/opt/arpokrat-ntf/ntf_dev/` |

Each instance has its own configuration directory (`NTF_SERVER_CFG_PATH`), its own identity made by `ntf-server init`
(`ca.crt`, `server.key`, `server.crt`, `fingerprint`; `ca.key` is moved offline after `init`) and therefore its own
address. These files hold no key and no password.

## Order

0. **Host**, once. The system users `ntf` and `ntf_dev`
   (`useradd --system --user-group --home-dir /nonexistent --shell /usr/sbin/nologin <role>`). The binary as
   `/opt/arpokrat-ntf/bin/ntf-server` (owner `root:root`, mode `0755`), its SHA-256 checked against the reference one
   (`README.md`). This folder's `database-setup.sql`, `ntf-token-purge.sql`, `ntf-ring-rollback.sql` and `ntf-ring-unique-rollback.sql`
   (used only to go back to a binary without patch 15 or without patch 16, below) in `/opt/arpokrat-ntf/deploy/`. For each
   instance (`<role>` is `ntf` or `ntf_dev`): `/etc/opt/arpokrat-ntf/<role>/` (owner `root:<role>`, mode `0750`), then
   `/etc/opt/arpokrat-ntf/<role>/server/` and `/var/opt/arpokrat-ntf/<role>/` (owner `<role>:<role>`, mode `0700`).
   The units (step 5) use these paths.
1. **Database**, once per instance, as the PostgreSQL superuser:
   `psql -X -v ON_ERROR_STOP=1 -v role=ntf -v db=ntf_server_store -f database-setup.sql`
   (and `-v role=ntf_dev -v db=ntf_server_store_dev` for the test instance). It creates the role, the database, the
   `pgcrypto` extension in schema `public` (the server's migrations call `public.digest`; without it the server stops
   at its first start) and the schema `ntf_server`.
2. **Identity**, as the instance's user:
   `NTF_SERVER_CFG_PATH=/etc/opt/arpokrat-ntf/<role>/server NTF_SERVER_LOG_PATH=/var/opt/arpokrat-ntf/<role> /opt/arpokrat-ntf/bin/ntf-server init --fqdn <name> --database=<db_connection>`
   (`openssl` must be installed). Move `ca.key` offline, then replace the INI with the example, after setting `host`.
3. **APNs CA store**: `/etc/ssl/cert.pem` with exactly Apple's two roots, made once per host by `apns-ca-store.sh`
   ("APNs CA store" below). Both instances read it, and neither starts without it.
4. **APNs keys**: one key per instance, each restricted ("APNs keys" below), as
   `/etc/opt/arpokrat-ntf/<role>/apns-key.p8` (owner `<role>`, mode `0400`), and its key ID as the one line
   `APNS_KEY_ID=<key ID>` of `/etc/opt/arpokrat-ntf/<role>/apns.env`. The unit gives the server the environment
   variables `APNS_KEY_FILE` (that path) and `APNS_KEY_ID`; without `apns.env` the unit does not start. The server
   refuses to start when either variable is missing or when the file is not an EC P-256 private key in PEM. It does
   not check the file's owner or mode: that is this step's job.
5. **Start**: the instance's unit ("Units" below) in `/etc/systemd/system/`, then `systemctl daemon-reload` and
   `systemctl enable --now ntf.service` (or `ntf_dev.service`). Before it opens the database or listens, right after
   it checks the APNs key, the server reads `/etc/ssl/cert.pem`. If the file is missing, unreadable by the instance's
   user, empty, or holds no certificate, the server writes one line and exits with status 1, before its version
   banner:
   `Error: APNs CA store /etc/ssl/cert.pem is missing, unreadable or holds no certificate: the server does not start until the store is fixed`.
   The unit starts it again 10 seconds later, three starts at most in two minutes; then `systemctl status <unit>`
   shows the unit `failed`, with that line among its last log lines (`journalctl -u <unit>` keeps every attempt).
   Fix the file, then `systemctl reset-failed <unit>` and `systemctl start <unit>`.
6. **Retention** (`ntf-token-purge.sql`, `systemd/`): copy the two purge units, write
   `/etc/opt/arpokrat-ntf/<role>/purge.env` from `production/purge.env` or `test/purge.env`, then
   `systemctl enable --now ntf-token-purge@ntf.timer ntf-token-purge@ntf_dev.timer`.

## Units

`systemd/ntf.service` (production) and `systemd/ntf_dev.service` (test) run `ntf-server start` as the instance's
user. They differ only in the instance's names and paths, and in the capability of production.

- **Environment.** `NTF_SERVER_CFG_PATH=/etc/opt/arpokrat-ntf/<role>/server` (the identity made by `init` and
  `ntf-server.ini`); `NTF_SERVER_LOG_PATH=/var/opt/arpokrat-ntf/<role>`, unused while `log_stats` and
  `prometheus_interval` stay off as both INIs have them; `APNS_KEY_FILE=/etc/opt/arpokrat-ntf/<role>/apns-key.p8`;
  `APNS_KEY_ID` from `apns.env`.
- **Port 443.** Only `ntf.service` holds a capability, `CAP_NET_BIND_SERVICE`, and its bounding set holds nothing
  else; `ntf_dev.service` holds none. Without it, the production server writes `binding to [::]:443`, then
  `Network.Socket.bind: permission denied`, and exits with status 1.
- **Log.** Standard output and standard error go to the journal only, tagged `ntf` or `ntf_dev`
  (`journalctl -u ntf.service`). The server writes no log file.
- **Stop.** `SIGINT`, as in upstream's own units: the server closes its database and writes `Server stopped`.
- **Restart.** After a failure, 10 seconds later; at most three starts in two minutes, then the unit stays `failed`
  until `systemctl reset-failed`.
- **Sandbox.** The whole file system is read-only (`ProtectSystem=strict`); the server writes no file, so no path is
  writable. No home directories, private `/tmp` and devices, no access to kernel tunables, modules, logs, the clock or
  the host name. A system-call allow-list (`@system-service` without `@privileged` and `@resources`); Unix, IPv4 and
  IPv6 sockets only; no writable and executable memory; no new namespaces, privileges or set-user-ID files. No
  program but the server's own binary and the libraries it loads can be executed (`NoExecPaths=/`, `ExecPaths=`): the
  server runs no other program. Each instance does not see the other's directory under `/etc/opt/arpokrat-ntf/`, key
  included (`InaccessiblePaths=`).
- `systemd-analyze security` rates `ntf.service` 1.4 and `ntf_dev.service` 1.2 ("OK"). What stays exposed is what the
  server has to do: use the network, reach any relay a client names, and, for production, bind port 443.
- If `log_stats` or `prometheus_interval` is turned on, give the unit `ReadWritePaths=/var/opt/arpokrat-ntf/<role>`
  (a drop-in): otherwise the server cannot write those files.

After `systemctl enable --now`, check that `systemctl status <unit>` shows `active (running)` and that
`journalctl -u <unit> -b` holds the banner `SMP notifications server v7.0.1.0 / <commit>` (the first seven
characters of `build/PATCHED_COMMIT`),
`PostgreSQL database schema: ntf_server`, `Serving NTF protocol on port 443 (TLS)...` (8443 for the test instance)
and `binding to [::]:443` (or 8443). The test instance also prints upstream's
`WARNING: the clients will use port 443 by default soon.` and a line about `smp-server.ini`: they are meant for SMP
servers and change nothing here.

The units were tested as user units on systemd 257: each hardening line alone and each unit whole (start, a TLS
handshake, stop, the store refusal, probes of what the sandbox hides), and upstream's notification server tests,
pushes included, under the test unit's sandbox. They were not run as system units.

## APNs keys

Two keys, made in Certificates, Identifiers & Profiles → Keys, Apple Push Notification service → Configure:

| Instance | Environment | Type of key | Topics | File readable by |
|---|---|---|---|---|
| test (port 8443) | Sandbox | Topic Specific | `com.arpokrat.app.dev` and `com.arpokrat.app.dev.voip` only | `ntf_dev` only |
| production (port 443) | Production | Topic Specific | `com.arpokrat.app` and `com.arpokrat.app.voip` only | `ntf` only |

- No key valid in both environments, no Team Scoped key and no key with another topic on either instance. By Apple's
  pages quoted below, APNs answers with an error when a key limited this way is used for the other environment or for
  another topic: someone who obtains the test instance's key gets a key that APNs refuses for the App Store app.
- **The `.voip` topic** (patch 15). The server sends a ringing call as a VoIP push to the instance's topic followed by
  `.voip` (Apple: for the `voip` push type, "the apns-topic header field must use your app's bundle ID with .voip
  appended to the end"), on the same connection and with the same key as its other pushes. A key without that topic
  makes APNs refuse every VoIP push (`TopicDisallowed`). Since patch 16 that refusal is taken as the server's, not the
  device's: the instance keeps every PushKit token it was given, sends no ring through that environment but one an hour
  (to learn when APNs accepts them again), and every registration reads ringing back as `INVALID,DISALLOWED` until a ring
  is accepted or the instance restarts. After the key is fixed (step 4 of "Order", then a restart), rings go to every
  device at once. Message pushes should go on, since each refusal answers its own request;
  that the refusals leave the shared connection usable was not tested against Apple. Apple's pages read here do not say whether the
  portal lists the `.voip` topic on its own for a Topic Specific key, nor whether an existing key's topics can be
  changed; if the key cannot cover both topics, a new key is made and installed (step 4 of "Order", then a restart).
- Each `.p8` file is owned by its instance's user, mode `0400`, in a directory that the other instance's user cannot
  enter: `/etc/opt/arpokrat-ntf/<role>/apns-key.p8`, in a directory owned by `root:<role>`, mode `0750`. The units
  also hide each instance's directory from the other. Check with
  `sudo -u ntf_dev cat <production key file>`: it must fail. The key is not copied anywhere else on the host.
- Apple lets a key be downloaded once (its pages say so); a lost key is revoked and replaced by a new one.

What Apple's pages say, read on 2026-11-26:
- "Create a private key to access a service" (<https://developer.apple.com/help/account/keys/create-a-private-key/>,
  last modified 2026-11-18): to configure an APNs key, "choose the environment configuration and type of key (Team
  Scoped or Topic Specific)"; "For keys that are Topic Specific, select the list of topics that will be associated
  with the key."
- "Establishing a token-based connection to APNs"
  (<https://developer.apple.com/documentation/usernotifications/establishing-a-token-based-connection-to-apns>, last
  modified 2026-10-08): team-scoped keys "restrict usage to either Sandbox or Production" and apply to every topic of
  the team; topic-specific keys send "to specific team topics within a single environment"; existing team-scoped keys
  that work in both environments "will continue to be supported", and Apple recommends environment-specific keys;
  sending with a key from another environment, or "to a nonassociated topic", "results in an error".
- Apple's older help page "Communicate with APNs using authentication tokens"
  (<https://developer.apple.com/help/account/capabilities/communicate-with-apns-using-authentication-tokens/>) still
  says "The signing key works for both the development and production environments": that is the unrestricted key
  this section rules out.

Not read on Apple's pages: the exact error APNs returns when a key is used outside its environment or topic. The first
push of each instance shows whether its key matches (see "APNs CA store", step 5, for the log lines to read).

## Retention

Every hour, `ntf-token-purge.sql` deletes the tokens that their client has not used for at least:

| Status | What it means | Deleted after |
|---|---|---|
| `INVALID…` | APNs reported the device token dead, or the topic wrong | 7 days |
| `EXPIRED` | expired | 7 days |
| `REGISTERED`, `NEW`, `CONFIRMED` | never verified by the client | 48 hours |
| `ACTIVE` | verified; deleted when `NTF_PURGE_ACTIVE=on` in `purge.env`, as both shipped files set it | 180 days |

Their subscriptions and last notifications are deleted with them. The server records the day of a token's last use,
not the hour, so a token is deleted between the delay and the delay plus one day after its last use. The database does
not record when a status changed: a token unused for longer than its delay is deleted at the next run after its status
changes. The job prints the number of tokens deleted per status and no token identifier.

`NTF_PURGE_ACTIVE` accepts `on`, `off`, or nothing:
- **an absent or empty `NTF_PURGE_ACTIVE` means off**: a `purge.env` without the line, or with `NTF_PURGE_ACTIVE=`
  and no value, keeps `ACTIVE` tokens;
- **both shipped files, `production/purge.env` and `test/purge.env`, say `NTF_PURGE_ACTIVE=on`**: a host that installs
  them deletes `ACTIVE` tokens unused for 180 days. Check the installed files with
  `grep -x 'NTF_PURGE_ACTIVE=on' /etc/opt/arpokrat-ntf/ntf/purge.env /etc/opt/arpokrat-ntf/ntf_dev/purge.env`, which
  must print both;
- any other value makes the job fail without deleting anything.

The server itself writes only `REGISTERED`, `CONFIRMED`, `ACTIVE` and `INVALID…`; the rules for `NEW` and `EXPIRED`
cover rows written by any other means.

"Used" means a command of the token's client: registration, verification, check, replacement, periodic interval, or a
subscription command. A push the server sends does not count. The Arpokrat app checks its token once a day while it
runs with its network, which keeps an `ACTIVE` token in use; the iOS notification extension does not contact this
server.

**What a deleted token's client does.** The server answers `AUTH` to any command about a deleted token. The app starts
again by itself at its next check: it registers the same device token again (`TNEW`, a new token ID and a new
verification push), verifies it when the push arrives (`TVFY`) and subscribes each of its queues again (`SNEW`); pushes
then resume.

**What the `ACTIVE` purge costs, in plain words.** If the Arpokrat app on an iPhone has not reached this server for
180 days, the server forgets that iPhone. From then on, that iPhone gets **no notification** of new messages, and
nothing tells its user. Messages themselves are delivered by the relays, not by this server: what stops is the
notice that one has arrived.
When the app is next opened with its network, it registers again by itself, and notifications start again once
Apple has delivered the new registration's verification push. This happens to people who keep the app installed
but do not open it for six months, and to people whose app cannot reach this server for six months (for example,
its connection held because Tor cannot start). An app opened with its network at least once in 180 days keeps its
token. What the purge buys: the server stops keeping, without limit, the device token and the per-conversation
notification keys of iPhones that deleted the app or were wiped without telling the server.

A running server keeps the subscriptions of a deleted token in memory: it stays subscribed to those queues at their
relays, and resubscribes them after a reconnection, until it restarts. A notification that arrives for them finds no
token and sends no push. A re-registration while the server runs works without a restart (test `Token deleted from
the database`).

## Going back to a binary without patch 15

The first start of a binary with patch 15 adds the store migration `20261209_arpokrat_ring` (two columns of `tokens`,
one of `subscriptions`, one index); patch 16 adds `20261211_arpokrat_ring_unique` (the index becomes unique). A binary
without the patch does not start on that database: its migrations do not include them, and `start` applies new
migrations only, never a removal. Before starting such a binary, with the instance stopped, as the instance's database
role:

`psql -X -v ON_ERROR_STOP=1 -v schema=ntf_server -f ntf-ring-rollback.sql`

It deletes the ring subscriptions (without the column, the older binary would take them for message subscriptions and
send a ringing call as a message push), drops the columns and the index, and removes the rows of both migrations (the
second when it was applied), in one transaction. The apps' cores find their ring subscriptions and PushKit tokens gone
and stay with message pushes.

## Going back from patch 16 to patch 15

A binary with patch 15 and without patch 16 does not start on a database that holds `20261211_arpokrat_ring_unique`.
Before starting it, with the instance stopped, as the instance's database role:

`psql -X -v ON_ERROR_STOP=1 -v schema=ntf_server -f ntf-ring-unique-rollback.sql`

It makes the PushKit token index non-unique again and removes the migration's row, in one transaction; no row changes.

## PostgreSQL's write-ahead log and ringing

Since patch 16 a ring reads its token and its subscription without a lock and writes nothing, so it adds no record of
its own to the write-ahead log. PostgreSQL can still log a page while a ring reads it, as for any read: when the page
holds row versions that earlier writes left dead and is nearly full (a "prune" record), and, only when the cluster has
data checksums or `wal_log_hints` on, the first read of a row after it changed (a full image of the page). Such a
record names the page, not the ring, and has no time of its own; the commit records around it do. Check
`SHOW data_checksums;` and `SHOW wal_log_hints;` on each cluster, and whether the WAL is archived or kept in backups:
that decides how long any such record stays.

## APNs CA store

The server checks Apple's certificate against the CAs in `/etc/ssl/cert.pem` (a path fixed in the code), and only
those. When the file is missing, unreadable or holds no certificate, the server does not start (patch 11); if the file
breaks while the server runs, it refuses to connect to APNs and sends no push (patch 10).
That file holds exactly the two roots that Apple's page "Setting up a remote notification server"
(<https://developer.apple.com/documentation/usernotifications/setting-up-a-remote-notification-server>, section
"Establish a trusted connection to APNs") names:

| Certificate | Address on Apple's page | SHA-256 of the DER certificate |
|---|---|---|
| AAA Certificate Services (Comodo CA Limited), valid until 2028-12-31 | <https://comodoca.my.salesforce.com/sfc/dist/version/download/?oid=00D1N000002Ljih&ids=0683l00000G9fLm&d=%2Fa%2F3l000000VbG0%2Fh70Hv.GWfGuD79pR_if0MtGjJFcUj.NRZS_RLqEyC_4&asPdf=false>, or the "AAACertificateServices 5/12/2020" certificate of <https://support.sectigo.com/Com_KnowledgeDetailPage?Id=kA03l00000117cL> | `d7a7a0fb5d7e2731d771e9484ebcdef71d5f0c3e0a2948782bc83ee0ea699ef4` |
| USERTrust RSA Certification Authority (The USERTRUST Network), valid until 2038-01-18 | "SHA-2 Root : USERTrust RSA Certification Authority" on <https://www.sectigo.com/knowledge-base/detail/Sectigo-Intermediate-Certificates/kA01N000000rfBO> | `e793c9b02fd8aa13e21c31228accb08119643b749c898964b1746d46c3d4cbd2` |

Sources of the fingerprints (read on 2026-11-25; they agree):
- **Apple**: its trust store, `apple-oss-distributions/security_certificates` on GitHub, tag
  `security_certificates-55349.120.10` (commit `b313971b`), where each root is the file
  `certificates/roots/<SHA-256>.cer`, and `certificates/hash_to_human_name.json` names both fingerprints above; the
  SHA-256 of each file equals its name.
- **Mozilla NSS** (`lib/ckfw/builtins/certdata.txt`, commit `8c60e757`): the same bytes for both certificates, and
  the same SHA-256 in its comments. NSS trusts AAA Certificate Services for e-mail only, which is why Debian's TLS store
  lacks it.
- **Debian 13** (`ca-certificates` 20250419+deb13u1): the same bytes for USERTrust RSA.
- Sectigo's pages could not be reached from the machine where this was written; `apns-ca-store.sh` checks whatever
  they serve against the values above.

Apple's news of 2024-10-17 (<https://developer.apple.com/news/?id=09za8wzy>): APNs moved its server certificates to
USERTrust RSA on 2025-01-20 (sandbox) and 2025-02-24 (production), and asks for both roots in the store.

**Procedure**, once per host, as root:
1. Check that nothing else reads `/etc/ssl/cert.pem` and that it does not exist yet. On Debian 13 it does not, and
   OpenSSL's default file is `/usr/lib/ssl/cert.pem` → `/etc/ssl/certs/ca-certificates.crt`, so programs that use
   OpenSSL's default store do not read the new file.
2. Download the two certificates from the addresses above (PEM or DER).
3. `deploy/apns-ca-store.sh <AAA file> <USERTrust file>`: it checks that each file holds one certificate with the
   expected SHA-256 and subject, and writes `/etc/ssl/cert.pem` (mode 0644) with the two, AAA first. It stops without
   writing anything on any difference; then do not use the files, and compare the sources again.
4. Start each instance ("Order", step 5). `Error: APNs CA store /etc/ssl/cert.pem is missing, unreadable or holds no
   certificate: the server does not start until the store is fixed`, followed by exit status 1, means the file is
   absent, not readable by the instance's user, not PEM, or holds no certificate: fix it and start again.
5. After the first push of each instance, read its log:
   - `APNs CA store /etc/ssl/cert.pem is missing, unreadable or holds no certificate: not connecting to <APNs host>,
     no push is sent until the store is fixed` means that the file broke after the server started, for the same
     reasons. The server does **not** fall back to the system store (patch 10). It writes this line at each
     connection attempt, three attempts per push, and the push is dropped. Fix the file; the next push connects,
     without a restart. A connection opened while the file was usable stays open.
   - `Error connecting to APNS: …` with `UnknownCa` means Apple's chain does not lead to these roots: no push leaves
     until the store is fixed.
   - A line `APNS error: …` with status 403 or 400 and a reason about the provider token or the topic means the
     instance's key does not match its environment or topic ("APNs keys").

The file written from the certificates in Apple's trust store is byte-identical to `tests/fixtures/apns_roots.pem` of
the branch; the test `APNS client / should trust only the CAs of its store…` shows that with it the client refuses a
server whose certificate comes from another CA, and accepts it once that CA is added.
