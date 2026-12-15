#!/usr/bin/env bash
# Provides pg_config, the libpq headers and libpq.so under $NTF_ROOT/toolchain/postgresql, from a pinned
# PostgreSQL 16 binary archive (the major version of Ubuntu 24.04's libpq-dev, which upstream's release image uses).
# It is used to compile and link postgresql-libpq and to run a throwaway server for the tests; the server binary
# records libpq.so.5 and loads the host's libpq at run time, as upstream's release binary does.
set -euo pipefail
. "$(dirname "$0")/env.sh"

PG_RELEASE=16.16.0
PG_ASSET="postgresql-$PG_RELEASE-x86_64-unknown-linux-gnu.tar.gz"
PG_SHA256=f668fbc685cdcb71d6a82f57035bed7d97b059e2d8a1d3adf317ec36c5e861d2
prefix="$NTF_ROOT/toolchain/postgresql"
dl="$NTF_ROOT/toolchain/dl"

if [ -x "$prefix/bin/pg_config" ]; then
  "$prefix/bin/pg_config" --version
  exit 0
fi

mkdir -p "$dl"
if [ ! -f "$dl/$PG_ASSET" ]; then
  curl --proto '=https' --tlsv1.2 -sSfL \
    "https://github.com/theseus-rs/postgresql-binaries/releases/download/$PG_RELEASE/$PG_ASSET" -o "$dl/$PG_ASSET.part"
  mv "$dl/$PG_ASSET.part" "$dl/$PG_ASSET"
fi
echo "$PG_SHA256  $dl/$PG_ASSET" | sha256sum -c -

tmp="$(mktemp -d "$NTF_ROOT/toolchain/pg.XXXXXX")"
tar -xzf "$dl/$PG_ASSET" -C "$tmp"
top="$(find "$tmp" -mindepth 1 -maxdepth 1 -type d | head -1)"
rm -rf "$prefix"
mv "$top" "$prefix"
rmdir "$tmp"
"$prefix/bin/pg_config" --version
