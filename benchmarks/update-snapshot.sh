#!/usr/bin/env bash
# Regenerate .filecoin-gas-snapshot against a throwaway fvm-anvil node.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo"

fvm_anvil="${FVM_ANVIL:-$HOME/fvm-anvil/target/release/fvm-anvil}"
port="${PORT:-18546}"
rpc="http://127.0.0.1:$port"
log="$(mktemp -t fvm-anvil.XXXXXX.log)"

if [[ ! -x $fvm_anvil ]]; then
    echo "no fvm-anvil at $fvm_anvil" >&2
    echo "build it with: cargo build --release -p fvm-anvil   (or set FVM_ANVIL)" >&2
    exit 1
fi

# every number depends on the node's ref-FVM and actor versions, so the local
# checkout has to be the revision CI pins or the regenerated snapshot will not survive review
pinned="$(sed -n 's/^  FVM_ANVIL_REV: *//p' .github/workflows/gas.yml)"
checkout="$(cd "$(dirname "$fvm_anvil")/../.." && git rev-parse HEAD 2>/dev/null || true)"
if [[ -n $checkout && -n $pinned && $checkout != "$pinned" ]]; then
    echo "warning: fvm-anvil is at ${checkout:0:10}, .github/workflows/gas.yml pins ${pinned:0:10}" >&2
    echo "         CI will not reproduce these numbers; bump the pin in the same commit or rebuild" >&2
fi

if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
    echo "port $port is in use; stop that node or set PORT" >&2
    exit 1
fi

forge build

# a fresh node per run: the runner prefills from genesis and cannot undo storage a
# previous run left behind, which would inflate every number
"$fvm_anvil" --port "$port" >"$log" 2>&1 &
node=$!
trap 'kill $node 2>/dev/null || true' EXIT

for _ in $(seq 120); do
    cast chain-id --rpc-url "$rpc" >/dev/null 2>&1 && break
    if ! kill -0 $node 2>/dev/null; then
        echo "fvm-anvil exited before accepting requests:" >&2
        tail -20 "$log" >&2
        exit 1
    fi
    sleep 0.5
done
cast chain-id --rpc-url "$rpc" >/dev/null

if ! benchmarks/run.py --rpc-url "$rpc" --output benchmarks/results/filecoin-gas.json; then
    echo "run failed; node log:" >&2
    tail -20 "$log" >&2
    exit 1
fi

echo
benchmarks/diff-snapshot.py
