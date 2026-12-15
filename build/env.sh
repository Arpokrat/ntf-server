# Sourced by the build scripts. Everything lives under the folder that holds build/ (NTF_ROOT).
NTF_ROOT="${NTF_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
export NTF_ROOT
export GHCUP_INSTALL_BASE_PREFIX="$NTF_ROOT/toolchain"
export CABAL_DIR="$NTF_ROOT/toolchain/cabal"
export CABAL_STORE_DIR="$NTF_ROOT/toolchain/cabal-store"
export PATH="$GHCUP_INSTALL_BASE_PREFIX/.ghcup/bin:/usr/local/bin:/usr/bin:/bin"
export LC_ALL=C.UTF-8
export LANG=C.UTF-8
export TZ=UTC
export SOURCE_DATE_EPOCH=1785507641

GHCUP_VERSION=0.2.7.0
GHCUP_SHA256=0b5ec529d12eb06cd258d9671668be41270cd26c5495f818b50f47bf4356f200
GHCUP_METADATA_COMMIT=98bb9eaff1bcc2914c14d45bbf2ced3ea4efd965
GHCUP_METADATA_SHA256=5f3dc6d226bbbafd694065b16fd3e97053bec0a3838c5bc3b8b18bc1ddc951e4
GHC_VERSION=9.6.3
GHC_BINDIST_URL=https://downloads.haskell.org/~ghc/9.6.3/ghc-9.6.3-x86_64-ubuntu20_04-linux.tar.xz
CABAL_VERSION=3.14.1.1
SIMPLEXMQ_TAG=v7.0.1
SIMPLEXMQ_COMMIT=27a37387be98d9c7ec0e62373e125539675d0095
BUILD_JOBS="${BUILD_JOBS:-8}"
LOCK_FILE="$HOME/.arpokrat-locks/build.lock"
export GHCUP_SKIP_UPDATE_CHECK=1
export TMPDIR="$NTF_ROOT/toolchain/tmp"
mkdir -p "$TMPDIR"
