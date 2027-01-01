#!/usr/bin/env bash
# Builds Goose programs to build/<name>.wasm and a standalone build/<name>.elf.
set -euo pipefail
cd "$(dirname "$0")"
if [[ $(uname -sm) != "Linux x86_64" ]]; then
    echo "The pinned build tools require Linux x86-64" >&2
    exit 1
fi

opt=${GOOSE_OPT:--O2}
case "$opt" in -O0|-O2) ;; *) echo "GOOSE_OPT must be -O0 or -O2" >&2; exit 2 ;; esac
mkdir -p build/tools

# Downloads a pinned release archive once and unpacks it into build/tools.
unpack() {
    local url="$1" sha="$2" dir="build/tools/$2" stage
    if [[ ! -d "$dir" ]]; then
        stage=$(mktemp -d build/tools/stage.XXXXXXXX)
        curl -fsSL --retry 3 "$url" -o "$stage/archive"
        echo "$sha  $stage/archive" | sha256sum --check --status
        mkdir "$stage/out"
        tar -xzf "$stage/archive" -C "$stage/out"
        mv "$stage/out" "$dir"
        rm -rf -- "$stage"
    fi
    unpacked="$dir"
}

if [[ -n "${GOOSEW:-}" ]]; then
    goosew_bin="$GOOSEW"
else
    pkg=goose-to-wasm-v2026.6-37-linux-x64
    unpack "https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-37/$pkg.tar.gz" \
        20c57ea9def5ac68da7521bdf53628f5366e8768d2f73b4cd551da5e12e79f41
    goosew_bin="$unpacked/$pkg/bin/goosew"
fi
if [[ -n "${WTIME_AOT:-}" ]]; then
    wtime_bin="$WTIME_AOT"
else
    unpack "https://github.com/mewhhaha/wtime/releases/download/v0.18.61/wtime-aot-v0.18.61-x86_64-unknown-linux-gnu.tar.gz" \
        c4983f7d27e3e46e32c82a49d00dee771cc86b3a91c55205e881f4ebd6b85ae9
    wtime_bin="$unpacked/wtime-aot"
fi

if [[ $# == 0 ]]; then set -- tests/driver.goose; fi
for source in "$@"; do
    name=${source##*/}
    name=${name%.goose}
    # Sparse stacks give each data stack plain addresses. The default pooled
    # memories test every load for its bank, which made X25519 almost 5 times
    # slower.
    "$goosew_bin" "$source" --target wasm-direct --wasm-bundled-host --wasm-memory64 \
        --wasm-sparse-stacks --wasm-max-pages 65536 "$opt" -o "build/$name.wasm"
    # Name the CPU level, or the result only runs on CPUs like the builder's.
    "$wtime_bin" "build/$name.wasm" --backend x64 --target-cpu x86-64-v3 --guard-pages -o "build/$name.elf"
done
