#!/usr/bin/env bash
# Tests deploy/database-setup.sql and deploy/ntf-token-purge.sql on a throwaway PostgreSQL cluster, offline.
#
#   purge-test.sh <ntf-server binary>          (DEPLOY_DIR=<dir> tests another copy of deploy/)
#
# The database is made by database-setup.sql and migrated by the server itself (init and one start with
# placeholder APNs values, a throwaway P-256 key, and that instance's CA certificate as /etc/ssl/cert.pem in the box's
# own /etc/ssl, since the server does not start without a usable store; the host's /etc/ssl is not changed). Tokens of every status and age, with subscriptions (some
# associated with a service) and last notifications, are inserted; the purge runs as the instance's role with
# purge_active absent, off, empty and invalid (nothing ACTIVE deleted, the invalid value deletes nothing at all),
# then on as the shipped purge.env sets it, then once more with the default schema. Everything is made in a scratch directory deleted at the end.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/env.sh"

server="$(cd "$(dirname "${1:?binary}")" && pwd)/$(basename "$1")"
deploy_dir="$(cd "${DEPLOY_DIR:-$NTF_ROOT/deploy}" && pwd)"
scratch="$NTF_ROOT/scratch-purge"
rm -rf "$scratch"
mkdir -p "$scratch/bin" "$scratch/home" "$scratch/tmp"
cp "$server" "$scratch/bin/ntf-server"

cat > "$scratch/inner.sh" <<'EOS'
set -euo pipefail
pg=/srv/ntf/postgresql/bin
s=/srv/ntf/scratch
deploy=/srv/ntf/deploy
step() { printf '\n### %s\n' "$*"; }
as_postgres() { "$pg/psql" -X -q -v ON_ERROR_STOP=1 -h 127.0.0.1 -U postgres "$@"; }
as_ntf() { "$pg/psql" -X -q -v ON_ERROR_STOP=1 -h 127.0.0.1 -U ntf -d ntf_server_store "$@"; }
q() { as_ntf -tA -c "SET search_path TO ntf_server" -c "$1"; }
fail() { echo "FAIL: $*"; exit 1; }
expect() { [ "$1" = "$2" ] && echo "ok: $3 = $2" || fail "$3: expected '$2', got '$1'"; }

step "throwaway PostgreSQL"
"$pg/initdb" -D $s/pgdata -U postgres --auth=trust --no-locale --encoding=UTF8 >$s/initdb.log
"$pg/pg_ctl" -D $s/pgdata -l $s/postgres.log -w -o "-h 127.0.0.1 -p 5432 -k $s" start >/dev/null
trap '"$pg/pg_ctl" -D $s/pgdata -m fast stop >/dev/null' EXIT
"$pg/postgres" --version

step "deploy/database-setup.sql"
as_postgres -v role=ntf -v db=ntf_server_store -f $deploy/database-setup.sql
as_ntf -tA -c "SELECT extname, extnamespace::regnamespace FROM pg_extension WHERE extname = 'pgcrypto'"

step "schema made by the server's migrations"
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out $s/apns-throwaway.p8 2>/dev/null
export NTF_SERVER_CFG_PATH=$s/etc NTF_SERVER_LOG_PATH=$s/var APNS_KEY_FILE=$s/apns-throwaway.p8 APNS_KEY_ID=THROWAWAY0
$s/bin/ntf-server init --ip 127.0.0.1 --database=postgresql://ntf@127.0.0.1:5432/ntf_server_store >/dev/null
sed -i 's/^port = 443$/port = 15443/; s/^# topic =$/topic = example.invalid.placeholder-topic/; s/^# team_id =$/team_id = PLACEHOLDR/' $s/etc/ntf-server.ini
cp $s/etc/ca.crt /etc/ssl/cert.pem
$s/bin/ntf-server start >$s/start.out 2>&1 &
pid=$!
for i in $(seq 1 30); do
  ss -ltn 2>/dev/null | grep -q ':15443 ' && break
  kill -0 $pid 2>/dev/null || { cat $s/start.out; fail "server exited"; }
  sleep 1
done
kill -INT $pid
wait $pid || true
rm -f $s/apns-throwaway.p8
q "SELECT name FROM migrations ORDER BY name" | tr '\n' ' '; echo

step "tokens, subscriptions and last notifications"
today=$(q "SELECT floor(extract(epoch FROM now()))::bigint / 86400 * 86400")
day=86400
as_ntf -v today=$today -v day=$day <<'SQL'
SET search_path TO ntf_server;
INSERT INTO smp_servers (smp_host, smp_port, smp_keyhash) VALUES ('relay.example', '5223', '\x01');
CREATE TEMP TABLE fixture (name text, status text, age_days int, kept_off boolean, kept_on boolean);
INSERT INTO fixture VALUES
  ('active-today',      'ACTIVE',               0,    true,  true),
  ('active-30d',        'ACTIVE',               30,   true,  true),
  ('active-90d',        'ACTIVE',               90,   true,  true),
  ('active-179d',       'ACTIVE',               179,  true,  true),
  ('active-180d',       'ACTIVE',               180,  true,  true),
  ('active-181d',       'ACTIVE',               181,  true,  false),
  ('active-365d',       'ACTIVE',               365,  true,  false),
  ('active-no-date',    'ACTIVE',               NULL, true,  true),
  ('confirmed-today',   'CONFIRMED',            0,    true,  true),
  ('confirmed-2d',      'CONFIRMED',            2,    true,  true),
  ('confirmed-3d',      'CONFIRMED',            3,    false, false),
  ('confirmed-30d',     'CONFIRMED',            30,   false, false),
  ('new-today',         'NEW',                  0,    true,  true),
  ('new-2d',            'NEW',                  2,    true,  true),
  ('new-3d',            'NEW',                  3,    false, false),
  ('new-30d',           'NEW',                  30,   false, false),
  ('expired-today',     'EXPIRED',              0,    true,  true),
  ('expired-6d',        'EXPIRED',              6,    true,  true),
  ('expired-7d',        'EXPIRED',              7,    true,  true),
  ('expired-8d',        'EXPIRED',              8,    false, false),
  ('expired-30d',       'EXPIRED',              30,   false, false),
  ('expired-no-date',   'EXPIRED',              NULL, true,  true),
  ('invalid-today',     'INVALID,TOPIC',        0,    true,  true),
  ('invalid-6d',        'INVALID,EXPIRED',      6,    true,  true),
  ('invalid-7d',        'INVALID,BAD',          7,    true,  true),
  ('invalid-8d',        'INVALID,TOPIC',        8,    false, false),
  ('invalid-30d',       'INVALID',              30,   false, false),
  ('invalid-unreg-30d', 'INVALID,UNREGISTERED', 30,   false, false),
  ('invalid-no-date',   'INVALID,EXPIRED',      NULL, true,  true),
  ('registered-today',  'REGISTERED',           0,    true,  true),
  ('registered-2d',     'REGISTERED',           2,    true,  true),
  ('registered-3d',     'REGISTERED',           3,    false, false),
  ('registered-30d',    'REGISTERED',           30,   false, false),
  ('registered-no-date','REGISTERED',           NULL, true,  true);
INSERT INTO tokens (token_id, push_provider, push_provider_token, status, verify_key, dh_priv_key, dh_secret, reg_code, cron_interval, updated_at)
  SELECT convert_to(name, 'UTF8'), 'apns_prod', convert_to('device-' || name, 'UTF8'), status, '\x00', '\x00', '\x00', '\x00', 0,
         CASE WHEN age_days IS NULL THEN NULL ELSE :today - age_days * :day END
  FROM fixture;
INSERT INTO subscriptions (subscription_id, token_id, smp_server_id, smp_notifier_id, smp_notifier_key, status, ntf_service_assoc)
  SELECT convert_to(name || '/' || n, 'UTF8'), convert_to(name, 'UTF8'), (SELECT smp_server_id FROM smp_servers),
         convert_to('notifier-' || name || '/' || n, 'UTF8'), '\x00', 'ACTIVE', n = 2
  FROM fixture, generate_series(1, 2) AS n;
INSERT INTO last_notifications (token_id, subscription_id, sent_at, nmsg_nonce, nmsg_data)
  SELECT convert_to(name, 'UTF8'), convert_to(name || '/1', 'UTF8'), now(), '\x00', '\x00' FROM fixture;
CREATE TABLE public.purge_fixture AS SELECT * FROM fixture;
SQL
n_all=$(q "SELECT count(*) FROM public.purge_fixture")
expect "$(q "SELECT count(*) FROM tokens")" "$n_all" "tokens before"
expect "$(q "SELECT count(*) FROM subscriptions")" $((2 * n_all)) "subscriptions before"
expect "$(q "SELECT count(*) FROM last_notifications")" "$n_all" "last notifications before"
expect "$(q "SELECT smp_notifier_count FROM smp_servers")" "$n_all" "service-associated notifier count before"

check_kept() {
  local column="$1" label="$2" kept_expected kept n_kept agg
  kept_expected=$(q "SELECT string_agg(name, ' ' ORDER BY name) FROM public.purge_fixture WHERE $column")
  kept=$(q "SELECT string_agg(convert_from(token_id, 'UTF8'), ' ' ORDER BY convert_from(token_id, 'UTF8')) FROM tokens")
  expect "$kept" "$kept_expected" "tokens kept ($label)"
  n_kept=$(q "SELECT count(*) FROM public.purge_fixture WHERE $column")
  expect "$(q "SELECT count(*) FROM subscriptions")" $((2 * n_kept)) "subscriptions left ($label)"
  expect "$(q "SELECT count(*) FROM subscriptions s LEFT JOIN tokens t USING (token_id) WHERE t.token_id IS NULL")" 0 "subscriptions without token ($label)"
  expect "$(q "SELECT count(*) FROM last_notifications")" "$n_kept" "last notifications left ($label)"
  expect "$(q "SELECT count(*) FROM last_notifications l LEFT JOIN tokens t USING (token_id) WHERE t.token_id IS NULL")" 0 "last notifications without token ($label)"
  expect "$(q "SELECT smp_notifier_count FROM smp_servers")" "$n_kept" "service-associated notifier count ($label)"
  agg=$(q "SELECT smp_notifier_count || ' ' || encode(smp_notifier_ids_hash, 'hex') FROM smp_servers")
  q "SELECT update_all_aggregates()" >/dev/null
  expect "$(q "SELECT smp_notifier_count || ' ' || encode(smp_notifier_ids_hash, 'hex') FROM smp_servers")" "$agg" "aggregates equal to a full recount ($label)"
}
names_no_token() {
  grep -qE 'active-|confirmed-|new-|expired-|invalid-|registered-|device-' "$1" && fail "the output names a token" || echo "ok: the output names no token"
}

step "deploy/ntf-token-purge.sql, purge_active absent"
as_ntf -v schema=ntf_server -f $deploy/ntf-token-purge.sql | tee $s/purge1.out
check_kept kept_off "purge_active absent"
for st in CONFIRMED EXPIRED INVALID NEW REGISTERED; do grep -q "$st" $s/purge1.out || fail "the output lacks $st"; done
grep -q ACTIVE $s/purge1.out && fail "ACTIVE purged with purge_active absent" || echo "ok: the output lists the purged statuses, and no ACTIVE"
names_no_token $s/purge1.out

step "purge_active=off, then empty (an unset NTF_PURGE_ACTIVE in the unit)"
as_ntf -v schema=ntf_server -v purge_active=off -f $deploy/ntf-token-purge.sql | tee $s/purge2.out
as_ntf -v schema=ntf_server -v purge_active= -f $deploy/ntf-token-purge.sql | tee -a $s/purge2.out
check_kept kept_off "off, empty"

step "purge_active=maybe: refused, nothing deleted"
q "UPDATE tokens SET updated_at = $today - 30 * $day WHERE convert_from(token_id, 'UTF8') = 'registered-today'" >/dev/null
q "UPDATE public.purge_fixture SET age_days = 30 WHERE name = 'registered-today'" >/dev/null
st=0; as_ntf -v schema=ntf_server -v purge_active=maybe -f $deploy/ntf-token-purge.sql >$s/purge3.out 2>&1 || st=$?
cat $s/purge3.out
[ "$st" != 0 ] && echo "ok: psql exited with status $st" || fail "an invalid purge_active was accepted"
grep -q 'invalid input syntax for type boolean' $s/purge3.out && echo "ok: the error names the boolean" || fail "unexpected error text"
expect "$(q "SELECT count(*) FROM tokens WHERE convert_from(token_id, 'UTF8') = 'registered-today'")" 1 "a purgeable token kept by the refused run"
q "UPDATE tokens SET updated_at = $today WHERE convert_from(token_id, 'UTF8') = 'registered-today'" >/dev/null
q "UPDATE public.purge_fixture SET age_days = 0 WHERE name = 'registered-today'" >/dev/null
check_kept kept_off "refused run"

step "purge_active from the shipped purge.env files: on"
for env in $deploy/production/purge.env $deploy/test/purge.env; do
  expect "$(grep -E '^NTF_PURGE_ACTIVE=' "$env")" "NTF_PURGE_ACTIVE=on" "NTF_PURGE_ACTIVE in ${env#$deploy/}"
done
shipped=$(sed -n 's/^NTF_PURGE_ACTIVE=//p' $deploy/production/purge.env)
as_ntf -v schema=ntf_server -v purge_active="$shipped" -f $deploy/ntf-token-purge.sql | tee $s/purge4.out
check_kept kept_on "purge_active on"
expect "$(grep -E '^ ?ACTIVE' $s/purge4.out | tr -s ' |' ' ' | sed 's/^ //; s/ $//')" "ACTIVE 2" "purged ACTIVE count"
names_no_token $s/purge4.out

step "second run with purge_active on, default schema"
as_ntf -v purge_active=on -f $deploy/ntf-token-purge.sql | tee $s/purge5.out
check_kept kept_on "second run"
echo "PURGE TEST PASSED"
EOS

ssl=(--tmpfs /etc/ssl)
for e in /etc/ssl/*; do
  [ "$e" = /etc/ssl/cert.pem ] || ssl+=(--ro-bind "$e" "$e")
done

status=0
bwrap --dev-bind / / --tmpfs /srv "${ssl[@]}" \
  --bind "$scratch" /srv/ntf/scratch \
  --ro-bind "$deploy_dir" /srv/ntf/deploy \
  --ro-bind "$NTF_ROOT/toolchain/postgresql" /srv/ntf/postgresql \
  --unshare-net --die-with-parent --chdir /srv/ntf/scratch \
  --setenv HOME /srv/ntf/scratch/home --setenv TMPDIR /srv/ntf/scratch/tmp \
  -- bash /srv/ntf/scratch/inner.sh || status=$?
rm -rf "$scratch"
test ! -e "$scratch" && echo "scratch directory deleted"
exit $status
