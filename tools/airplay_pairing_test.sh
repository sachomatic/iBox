#!/usr/bin/env bash
# Builds and runs tools/airplay_pairing_test.c natively (x86-64 Linux, e.g. the
# ibox-tc Docker image, which has no host compiler by default: gcc is installed on
# the fly in the throwaway container).
#   MSYS_NO_PATHCONV=1 docker run --rm -v "C:/path/to/iBox:/src" ibox-tc bash /src/tools/airplay_pairing_test.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if ! command -v gcc >/dev/null; then
    apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq gcc libc6-dev >/dev/null
fi
B="$ROOT/third_party/bearssl-0.6"
M="$ROOT/third_party/monocypher"
OUT="$(mktemp -d)"
gcc -O2 -Wall -Wextra -Wno-unused-parameter -I"$ROOT/src/airplay" -I"$M" -I"$B/inc" -I"$B/src" \
    "$ROOT/tools/airplay_pairing_test.c" "$ROOT/src/airplay/IBAirPlayPairing.c" \
    "$M/monocypher.c" "$M/monocypher-ed25519.c" \
    "$B/src/symcipher/aes_ct.c" "$B/src/symcipher/aes_ct_enc.c" "$B/src/symcipher/aes_ct_ctr.c" \
    -o "$OUT/airplay_pairing_test"
"$OUT/airplay_pairing_test"
