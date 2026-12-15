#!/usr/bin/env bash
# Runs upstream's test binary from a built tree, offline, against a throwaway PostgreSQL cluster.
#
#   test.sh <work-dir> <hspec arguments...>      e.g. test.sh build/work/patched -m "Notifications push size"
#
# <work-dir> is a directory made by build.sh (it holds simplexmq/ with dist-newstyle/). The cluster and the test
# binary share one network namespace with loopback only; the cluster is deleted when the run ends.
# The box has its own /etc/ssl (the host's entries, read-only) whose cert.pem is the tree's
# tests/fixtures/apns_roots.pem, Apple's two APNs roots, when the tree has that file: the server refuses to start
# without a usable /etc/ssl/cert.pem, and upstream's CLI test starts it. The host's /etc/ssl is not changed.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/env.sh"

work="$(cd "${1:?work dir}" && pwd)"
shift
tree="$work/simplexmq"
bin="$(find "$tree/dist-newstyle" -name simplexmq-test -type f -executable)"
test "$(printf '%s\n' "$bin" | wc -l)" = 1
run="$work/test-run"
rm -rf "$run"
mkdir -p "$run/home" "$run/tmp"

cat > "$run/inner.sh" <<'EOS'
set -eu
pg=/srv/ntf/postgresql/bin
data=/srv/ntf/run/pgdata
"$pg/initdb" -D "$data" -U postgres --auth=trust --no-locale --encoding=UTF8 >/srv/ntf/run/initdb.log
"$pg/pg_ctl" -D "$data" -l /srv/ntf/run/postgres.log -w \
  -o "-h 127.0.0.1 -p 5432 -k /srv/ntf/run -c fsync=off -c max_connections=300" start >/dev/null
trap '"$pg/pg_ctl" -D "$data" -m fast stop >/dev/null' EXIT
cd /srv/ntf/src
rm -rf tests/tmp
status=0
"$@" || status=$?
exit $status
EOS

ssl=(--tmpfs /etc/ssl)
for e in /etc/ssl/*; do
  [ "$e" = /etc/ssl/cert.pem ] || ssl+=(--ro-bind "$e" "$e")
done
if [ -f "$tree/tests/fixtures/apns_roots.pem" ]; then
  ssl+=(--ro-bind "$tree/tests/fixtures/apns_roots.pem" /etc/ssl/cert.pem)
fi

status=0
bwrap --dev-bind / / --tmpfs /srv "${ssl[@]}" \
  --bind "$tree" /srv/ntf/src \
  --bind "$run" /srv/ntf/run \
  --ro-bind "$NTF_ROOT/toolchain/postgresql" /srv/ntf/postgresql \
  --unshare-net --die-with-parent --chdir /srv/ntf/src \
  --setenv HOME /srv/ntf/run/home --setenv TMPDIR /srv/ntf/run/tmp \
  --setenv PGHOST 127.0.0.1 --setenv PGPORT 5432 \
  --setenv PATH "/srv/ntf/postgresql/bin:$PATH" \
  -- bash /srv/ntf/run/inner.sh "${bin/#$tree//srv/ntf/src}" "$@" || status=$?
rm -rf "$run/pgdata"
exit $status
