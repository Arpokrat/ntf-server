#!/usr/bin/env bash
# Local smoke run of a built ntf-server, on loopback only: `init` with a throwaway CA, a `start` without [APNS]
# values, `start`s with placeholder values and no APNs key variables, then a `start` with a throwaway P-256 key made
# by openssl, first with each kind of unusable /etc/ssl/cert.pem (each start must be refused), then with a usable one,
# and a `start` of each instance with its example configuration from deploy/ (production's port 443 replaced, PGHOST
# pointing the socket connection at the throwaway cluster). Everything is made in a scratch directory that is deleted
# at the end, the throwaway CAs and key included. The box has its own /etc/ssl (the host's entries, read-only, and no
# cert.pem until the script writes one); the host's /etc/ssl is not changed.
#
#   smoke.sh <ntf-server binary>
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/env.sh"

server="$(cd "$(dirname "${1:?binary}")" && pwd)/$(basename "$1")"
scratch="$NTF_ROOT/scratch-smoke"
rm -rf "$scratch"
mkdir -p "$scratch/bin" "$scratch/home" "$scratch/tmp"
cp "$server" "$scratch/bin/ntf-server"

cat > "$scratch/inner.sh" <<'EOS'
set -u
pg=/srv/ntf/postgresql/bin
s=/srv/ntf/scratch
export NTF_SERVER_CFG_PATH=$s/etc NTF_SERVER_LOG_PATH=$s/var
unset APNS_KEY_FILE APNS_KEY_ID
step() { printf '\n### %s\n' "$*"; }

step "network interfaces in this namespace"
ip -brief address 2>/dev/null || cat /proc/net/dev

step "throwaway PostgreSQL"
"$pg/initdb" -D $s/pgdata -U postgres --auth=trust --no-locale --encoding=UTF8 >$s/initdb.log
"$pg/pg_ctl" -D $s/pgdata -l $s/postgres.log -w -o "-h 127.0.0.1 -p 5432 -k $s" start >/dev/null
trap '"$pg/pg_ctl" -D $s/pgdata -m fast stop >/dev/null' EXIT
step "databases of both instances, deploy/database-setup.sql"
"$pg/psql" -X -q -h 127.0.0.1 -U postgres -v role=ntf -v db=ntf_server_store -f /srv/ntf/deploy/database-setup.sql
"$pg/psql" -X -q -h 127.0.0.1 -U postgres -v role=ntf_dev -v db=ntf_server_store_dev -f /srv/ntf/deploy/database-setup.sql
"$pg/psql" -X -q -h 127.0.0.1 -U postgres -d ntf_server_store_dev -tAc "SELECT extname, extnamespace::regnamespace FROM pg_extension WHERE extname = 'pgcrypto'"

step "ntf-server init"
$s/bin/ntf-server init --ip 127.0.0.1 --database=postgresql://ntf@127.0.0.1:5432/ntf_server_store
echo "exit status $?"
ls $s/etc
sed -i 's/^port = 443$/port = 15443/' $s/etc/ntf-server.ini
step "[APNS] section written by init"
sed -n '/^\[APNS\]/,$p' $s/etc/ntf-server.ini

step "start without topic and team_id"
timeout 20 $s/bin/ntf-server start
echo "exit status $?"

sed -i 's/^# topic =$/topic = example.invalid.placeholder-topic/; s/^# team_id =$/team_id = PLACEHOLDR/' $s/etc/ntf-server.ini
sed -n '/^\[APNS\]/,$p' $s/etc/ntf-server.ini

step "start with placeholder topic and team_id, neither APNS_KEY_FILE nor APNS_KEY_ID"
timeout 20 $s/bin/ntf-server start
echo "exit status $?"

step "start with APNS_KEY_ID only"
APNS_KEY_ID=THROWAWAY0 timeout 20 $s/bin/ntf-server start
echo "exit status $?"

step "start with APNS_KEY_FILE naming the CA key (Ed448, not P-256)"
APNS_KEY_FILE=$s/etc/ca.key APNS_KEY_ID=THROWAWAY0 timeout 20 $s/bin/ntf-server start
echo "exit status $?"

step "start with a throwaway P-256 key made by openssl"
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out $s/apns-throwaway.p8
chmod 600 $s/apns-throwaway.p8
openssl pkey -in $s/apns-throwaway.p8 -noout -text | grep -E 'NIST CURVE|ASN1 OID'
export APNS_KEY_FILE=$s/apns-throwaway.p8 APNS_KEY_ID=THROWAWAY0

refusal="APNs CA store /etc/ssl/cert.pem is missing, unreadable or holds no certificate: the server does not start until the store is fixed"
for store in missing empty der key-only unreadable; do
  step "start with the throwaway key and /etc/ssl/cert.pem $store"
  rm -f /etc/ssl/cert.pem
  case $store in
    empty) : >/etc/ssl/cert.pem ;;
    der) openssl x509 -in $s/etc/ca.crt -outform DER -out /etc/ssl/cert.pem ;;
    key-only) openssl genpkey -algorithm ED25519 -out /etc/ssl/cert.pem ;;
    unreadable) cp $s/etc/ca.crt /etc/ssl/cert.pem && chmod 000 /etc/ssl/cert.pem ;;
  esac
  ls -l /etc/ssl/cert.pem 2>&1
  timeout 20 $s/bin/ntf-server start >$s/refused.out 2>&1
  code=$?
  cat $s/refused.out
  echo "exit status $code"
  if [ $code = 1 ] && grep -qF "$refusal" $s/refused.out && ! grep -q '^Serving NTF protocol' $s/refused.out; then
    echo "--- start refused, as expected"
  else
    echo "--- UNEXPECTED: the server did not refuse to start"
  fi
done
step "a usable /etc/ssl/cert.pem: this instance's CA certificate"
rm -f /etc/ssl/cert.pem
cp $s/etc/ca.crt /etc/ssl/cert.pem
chmod 0644 /etc/ssl/cert.pem
ls -l /etc/ssl/cert.pem

step "start with the throwaway key and the usable store"
$s/bin/ntf-server start >$s/start.out 2>&1 &
pid=$!
for i in $(seq 1 30); do
  ss -ltn 2>/dev/null | grep -q ':15443 ' && break
  sleep 1
done
sleep 3
echo "--- listening sockets"
ss -ltnp 2>/dev/null | sed 's/users:.*//'
echo "--- server still running: $(kill -0 $pid 2>/dev/null && echo yes || echo no)"
echo "--- TLS handshake on loopback (certificate chain subjects)"
timeout 5 openssl s_client -connect 127.0.0.1:15443 -alpn ntf/1 -showcerts </dev/null 2>/dev/null | grep -E '^ *[0-9] s:|^ *i:|ALPN' || true
kill -INT $pid 2>/dev/null
wait $pid
echo "exit status $?"
echo "--- server output"
cat $s/start.out
echo "--- key material in the server output: $(grep -v -- '-----' $s/apns-throwaway.p8 | grep -c -F -f - $s/start.out || true) lines"

for inst in production test; do
  step "start with deploy/$inst/ntf-server.ini"
  cfg=$s/etc-$inst
  NTF_SERVER_CFG_PATH=$cfg NTF_SERVER_LOG_PATH=$s/var-$inst $s/bin/ntf-server init --ip 127.0.0.1 >/dev/null 2>&1
  cp /srv/ntf/deploy/$inst/ntf-server.ini $cfg/ntf-server.ini
  sed -i 's/^port = 443$/port = 15443/' $cfg/ntf-server.ini
  diff /srv/ntf/deploy/$inst/ntf-server.ini $cfg/ntf-server.ini
  port=$(sed -n 's/^port = //p' $cfg/ntf-server.ini)
  PGHOST=$s NTF_SERVER_CFG_PATH=$cfg NTF_SERVER_LOG_PATH=$s/var-$inst $s/bin/ntf-server start >$s/start-$inst.out 2>&1 &
  pid=$!
  for i in $(seq 1 30); do
    ss -ltn 2>/dev/null | grep -q ":$port " && break
    kill -0 $pid 2>/dev/null || break
    sleep 1
  done
  sleep 2
  echo "--- server still running: $(kill -0 $pid 2>/dev/null && echo yes || echo no)"
  kill -INT $pid 2>/dev/null
  wait $pid
  echo "exit status $?"
  grep -v -E '^Fingerprint|^Server address' $s/start-$inst.out
done
rm -f $s/apns-throwaway.p8
unset APNS_KEY_FILE APNS_KEY_ID
echo "--- throwaway key deleted: $(test -e $s/apns-throwaway.p8 && echo no || echo yes)"
EOS

ssl=(--tmpfs /etc/ssl)
for e in /etc/ssl/*; do
  [ "$e" = /etc/ssl/cert.pem ] || ssl+=(--ro-bind "$e" "$e")
done

status=0
bwrap --dev-bind / / --tmpfs /srv "${ssl[@]}" \
  --bind "$scratch" /srv/ntf/scratch \
  --ro-bind "$NTF_ROOT/toolchain/postgresql" /srv/ntf/postgresql \
  --ro-bind "$NTF_ROOT/deploy" /srv/ntf/deploy \
  --unshare-net --die-with-parent --chdir /srv/ntf/scratch \
  --setenv HOME /srv/ntf/scratch/home --setenv TMPDIR /srv/ntf/scratch/tmp \
  -- bash /srv/ntf/scratch/inner.sh || status=$?
rm -rf "$scratch"
test ! -e "$scratch" && echo "scratch directory deleted (throwaway CA included)"
exit $status
