#!/usr/bin/env bash
# Builds ntf-server from simplexmq at the pinned commit, with or without the patch series patches/0*.patch.
#
#   build.sh unpatched <output-file>
#   build.sh patched   <output-file>
#   FREEZE_ONLY=1 build.sh unpatched -    (writes build/cabal.project.freeze from the solver)
#
# Every run starts from a fresh clone, an empty dist-newstyle and an empty cabal store (the download cache in
# $CABAL_DIR is shared; Hackage tarballs are checked against the index). The tree, the cabal
# directories and the PostgreSQL client files are mapped to fixed paths under /srv/ntf with bubblewrap, so the
# result does not depend on where this folder lives. Sources are fetched first; the compile runs with no network.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/env.sh"

variant="${1:?unpatched|patched}"
out="${2:?output file}"
repo="${SIMPLEXMQ_REPO:-https://github.com/simplex-chat/simplexmq}"
patches=("$NTF_ROOT"/patches/0*.patch)
freeze="$here/cabal.project.freeze"
work="$NTF_ROOT/build/work/$variant"
log_dir="$NTF_ROOT/build/logs"
mkdir -p "$log_dir" "$(dirname "$out")"
log="$log_dir/build-$variant-$(date -u +%Y%m%dT%H%M%SZ).log"
exec > >(tee -a "$log") 2>&1

echo "== ntf-server $variant build, $(date -u +%FT%TZ), log $log"
command -v ghc cabal bwrap git strip >/dev/null
ghc --numeric-version | grep -qx "$GHC_VERSION"
cabal --numeric-version | grep -qx "$CABAL_VERSION"
"$NTF_ROOT/toolchain/postgresql/bin/pg_config" --version

rm -rf "$work"
mkdir -p "$work/store" "$work/home" "$work/tmp"
sed "s#$CABAL_DIR#/srv/ntf/cabal#g" "$CABAL_DIR/config" > "$work/home/cabal-config"

git clone --quiet --no-checkout "$repo" "$work/simplexmq"
git -C "$work/simplexmq" -c advice.detachedHead=false checkout --quiet "$SIMPLEXMQ_COMMIT"
test "$(git -C "$work/simplexmq" rev-parse HEAD)" = "$SIMPLEXMQ_COMMIT"
for attempt in 1 2 3 4 5; do
  git -C "$work/simplexmq" submodule --quiet update --init --recursive && break
  [ "$attempt" = 5 ] && exit 1
  sleep 5
done
git -C "$work/simplexmq" submodule status --recursive

if [ "$variant" = patched ]; then
  test -f "${patches[0]}"
  sha256sum "${patches[@]}"
  # The committer identity and date are fixed so that the commits, whose hash the binary embeds, are reproduced exactly.
  GIT_COMMITTER_NAME=Arpokrat GIT_COMMITTER_EMAIL=dev@arpokrat.com \
    git -C "$work/simplexmq" -c user.useConfigOnly=false -c commit.gpgSign=false \
    am --quiet --committer-date-is-author-date "${patches[@]}"
  if [ -f "$here/PATCHED_COMMIT" ]; then
    test "$(git -C "$work/simplexmq" rev-parse HEAD)" = "$(cat "$here/PATCHED_COMMIT")"
  fi
elif [ "$variant" != unpatched ]; then
  echo "unknown variant $variant" >&2
  exit 2
fi
echo "source HEAD $(git -C "$work/simplexmq" rev-parse HEAD)"

# cabal re-syncs its source-repository-package checkouts on every build; local mirrors keep the compile offline.
mkdir -p "$work/mirrors"
: > "$work/home/.gitconfig"
git config --file "$work/home/.gitconfig" protocol.file.allow always
mirror() {
  local url="$1" name
  name="$(printf '%s' "$url" | sed -E 's#^https://github.com/##; s#\.git$##; s#/#_#g')"
  [ -d "$work/mirrors/$name.git" ] && return 0
  for attempt in 1 2 3 4 5; do
    git clone --quiet --mirror "$url" "$work/mirrors/$name.git" && break
    [ "$attempt" = 5 ] && exit 1
    rm -rf "$work/mirrors/$name.git"
    sleep 5
  done
  git config --file "$work/home/.gitconfig" "url./srv/ntf/mirrors/$name.git.insteadOf" "$url"
}
for url in $(awk '/^source-repository-package/{s=1} s && $1=="location:"{print $2; s=0}' "$work/simplexmq/cabal.project" | sort -u); do
  mirror "$url"
done
if [ -f "$freeze" ]; then
  cp "$freeze" "$work/simplexmq/cabal.project.freeze"
  sha256sum "$freeze"
fi

box_args() {
  BOX=(--dev-bind / / --tmpfs /srv
    --bind "$work/simplexmq" /srv/ntf/src
    --bind "$CABAL_DIR" /srv/ntf/cabal
    --bind "$work/store" /srv/ntf/store
    --bind "$work/home" /srv/ntf/home
    --bind "$work/tmp" /srv/ntf/tmp
    --ro-bind "$work/mirrors" /srv/ntf/mirrors
    --ro-bind "$NTF_ROOT/toolchain/postgresql" /srv/ntf/postgresql
    --chdir /srv/ntf/src --die-with-parent
    --setenv HOME /srv/ntf/home --setenv CABAL_DIR /srv/ntf/cabal --setenv CABAL_CONFIG /srv/ntf/home/cabal-config
    --setenv TMPDIR /srv/ntf/tmp
    --setenv PATH "/srv/ntf/postgresql/bin:$PATH")
  if [ "$1" = offline ]; then BOX+=(--unshare-net); fi
}

cabal_flags=(--store-dir=/srv/ntf/store build --enable-tests -fserver_postgres)

box_args online
if [ "${FREEZE_ONLY:-0}" = 1 ]; then
  rm -f "$work/simplexmq/cabal.project.freeze"
  bwrap "${BOX[@]}" -- cabal --store-dir=/srv/ntf/store freeze --enable-tests -fserver_postgres
  cp "$work/simplexmq/cabal.project.freeze" "$freeze"
  sha256sum "$freeze"
  exit 0
fi
for attempt in 1 2 3 4 5; do
  if bwrap "${BOX[@]}" -- cabal "${cabal_flags[@]}" --only-download all; then break; fi
  [ "$attempt" = 5 ] && exit 1
  echo "fetch attempt $attempt failed, retrying"
  sleep 5
done

for url in $(find "$work/simplexmq/dist-newstyle/src" -name .gitmodules -exec git config --file {} --get-regexp '^submodule\..*\.url$' \; | awk '{print $2}' | sort -u); do
  mirror "$url"
done
cat "$work/home/.gitconfig"

mkdir -p "$(dirname "$LOCK_FILE")"
box_args offline
echo "== compile, offline, waiting for $LOCK_FILE"
flock "$LOCK_FILE" nice -n 10 bwrap "${BOX[@]}" -- cabal "${cabal_flags[@]}" --jobs="$BUILD_JOBS" all
echo "== compiled $(date -u +%FT%TZ)"

bin="$(find "$work/simplexmq/dist-newstyle" -name ntf-server -type f -executable)"
test "$(printf '%s\n' "$bin" | wc -l)" = 1
cp "$bin" "$out.unstripped"
strip -o "$out" "$out.unstripped"
chmod 0755 "$out"
rm -f "$out.unstripped"
cp "$work/simplexmq/dist-newstyle/cache/plan.json" "$out.plan.json"
sha256sum "$out" | tee "$out.sha256"
file "$out"
echo "== done $(date -u +%FT%TZ)"
