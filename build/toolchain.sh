#!/usr/bin/env bash
# Installs GHC and cabal-install under $NTF_ROOT/toolchain with ghcup, from pinned and hashed downloads.
set -euo pipefail
. "$(dirname "$0")/env.sh"

dl="$NTF_ROOT/toolchain/dl"
mkdir -p "$dl" "$GHCUP_INSTALL_BASE_PREFIX/.ghcup/bin" "$CABAL_DIR" "$CABAL_STORE_DIR"

fetch() {
  local url="$1" out="$2" sum="$3"
  if [ ! -f "$out" ]; then
    curl --proto '=https' --tlsv1.2 -sSfL "$url" -o "$out.part"
    mv "$out.part" "$out"
  fi
  echo "$sum  $out" | sha256sum -c -
}

fetch "https://downloads.haskell.org/~ghcup/$GHCUP_VERSION/x86_64-linux-ghcup-$GHCUP_VERSION" \
  "$dl/x86_64-linux-ghcup-$GHCUP_VERSION" "$GHCUP_SHA256"
install -m 0755 "$dl/x86_64-linux-ghcup-$GHCUP_VERSION" "$GHCUP_INSTALL_BASE_PREFIX/.ghcup/bin/ghcup"

# ghcup's default metadata host is not reachable from here; the same repository is taken from codeload at a fixed commit.
fetch "https://codeload.github.com/haskell/ghcup-metadata/tar.gz/$GHCUP_METADATA_COMMIT" \
  "$dl/ghcup-metadata-$GHCUP_METADATA_COMMIT.tar.gz" "$GHCUP_METADATA_SHA256"
meta_dir="$dl/meta"
mkdir -p "$meta_dir"
tar -xzf "$dl/ghcup-metadata-$GHCUP_METADATA_COMMIT.tar.gz" -C "$meta_dir"
meta="$meta_dir/ghcup-metadata-$GHCUP_METADATA_COMMIT/ghcup-0.1.0.yaml"

ghcup_() { ghcup --url-source="file://$meta" "$@"; }

# Upstream's release image (ubuntu:24.04) gets this bindist from the same metadata; it is forced here so the
# compiler and its boot libraries are the ones upstream's binaries were linked with.
ghc_tar="$dl/$(basename "$GHC_BINDIST_URL")"
ghc_sum="$(awk -v f="./$(basename "$GHC_BINDIST_URL")" '$2==f{print $1}' "$dl/SHA256SUMS" 2>/dev/null || true)"
if [ -z "$ghc_sum" ]; then
  curl --proto '=https' --tlsv1.2 -sSfL "https://downloads.haskell.org/~ghc/$GHC_VERSION/SHA256SUMS" -o "$dl/SHA256SUMS"
  ghc_sum="$(awk -v f="./$(basename "$GHC_BINDIST_URL")" '$2==f{print $1}' "$dl/SHA256SUMS")"
fi
grep -q "dlHash: $ghc_sum" "$meta"
fetch "$GHC_BINDIST_URL" "$ghc_tar" "$ghc_sum"

if ! ghcup_ whereis ghc "$GHC_VERSION" >/dev/null 2>&1; then
  ghcup_ install ghc --force -u "file://$ghc_tar" "$GHC_VERSION"
fi
if ! ghcup_ whereis cabal "$CABAL_VERSION" >/dev/null 2>&1; then
  ghcup_ install cabal "$CABAL_VERSION"
fi
# The bindist's hsc2hs wrapper forces the gold linker for the helper programs it compiles and runs to compute
# constants; binutils 2.44 ships no gold. Those helpers never reach the output, so the system linker is used.
sed -i 's/^HSC2HS_EXTRA="--lflag=-fuse-ld=gold"$/HSC2HS_EXTRA=""/' \
  "$GHCUP_INSTALL_BASE_PREFIX/.ghcup/ghc/$GHC_VERSION/bin/hsc2hs-ghc-$GHC_VERSION"
ghcup_ set ghc "$GHC_VERSION"
ghcup_ set cabal "$CABAL_VERSION"

# build.sh reads $CABAL_DIR/config and the Hackage index; the freeze's index-state pins what is read from the index.
[ -f "$CABAL_DIR/config" ] || cabal user-config init
sed -i 's#^  url: http://hackage.haskell.org/$#  url: https://hackage.haskell.org/#' "$CABAL_DIR/config"
cabal update

ghc --version
cabal --version
