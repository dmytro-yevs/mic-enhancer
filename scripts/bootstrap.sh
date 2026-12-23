#!/bin/sh
# Clones pinned third-party dependencies into vendor/ and builds the DeepFilterNet C library.
set -eu
cd "$(dirname "$0")/.."
mkdir -p vendor
clone() { # name url commit
  if [ ! -d "vendor/$1/.git" ]; then git clone -q "$2" "vendor/$1"; fi
  git -C "vendor/$1" fetch -q --depth 1 origin "$3" 2>/dev/null || true
  git -C "vendor/$1" checkout -q "$3"
}
clone DeepFilterNet https://github.com/Rikorose/DeepFilterNet.git 7b14b895fe7fc42cab72b4a4c1e49c982bd6404b
clone libASPL https://github.com/gavv/libASPL.git 633e0f70203edd87d320fc5a3cae901e1363aac5
# --remap-path-prefix: the library's panic messages name source paths; do not
# embed the builder's home directory in them.
(cd vendor/DeepFilterNet && MACOSX_DEPLOYMENT_TARGET=14.0 \
  CARGO_ENCODED_RUSTFLAGS="--remap-path-prefix=$HOME=~" cargo build --release -p deep_filter --no-default-features --features capi --lib)
