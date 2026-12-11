# Regenerates the files CI checks against the contract. See AGENTS.md.

# where `cargo build --release -p fvm-anvil` leaves the node; CI builds it at the same path
FVM_ANVIL ?= $(HOME)/fvm-anvil/target/release/fvm-anvil
GAS_PORT ?= 18546
GAS_RPC := http://127.0.0.1:$(GAS_PORT)

.PHONY: vectors abi gas

vectors:
	forge script script/ScriptVectors.s.sol
	forge script script/StorageVectors.s.sol

abi:
	node clients/ts/scripts/generate-abi.mjs

# the benchmark measures from genesis state, so each run gets a node of its own and stops it after
gas:
	@test -x "$(FVM_ANVIL)" || { echo "no fvm-anvil at $(FVM_ANVIL): build it (see AGENTS.md) or pass FVM_ANVIL=<path>"; exit 1; }
	@! cast chain-id --rpc-url $(GAS_RPC) >/dev/null 2>&1 || { echo "a node already answers on $(GAS_RPC): stop it, or pass GAS_PORT=<free port>"; exit 1; }
	forge build
	@"$(FVM_ANVIL)" --port $(GAS_PORT) >/dev/null 2>&1 & node=$$!; \
	trap 'kill $$node 2>/dev/null' EXIT; \
	for _ in $$(seq 60); do cast chain-id --rpc-url $(GAS_RPC) >/dev/null 2>&1 && break; sleep 2; done; \
	benchmarks/run.py --rpc-url $(GAS_RPC) --output benchmarks/results/filecoin-gas.json
