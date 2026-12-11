# Regenerates the files CI checks against the contract.

# what every generated file is compiled from
CONTRACTS := $(shell find src test/mocks -name '*.sol') foundry.toml foundry.lock

ABI := clients/ts/src/abi/generated.ts
GAS := .filecoin-gas-snapshot

.PHONY: vectors abi gas
vectors: vectors/script.json vectors/storage.json
abi: $(ABI)
gas: $(GAS)

vectors/script.json: script/ScriptVectors.s.sol $(CONTRACTS)
	forge script $<

vectors/storage.json: script/StorageVectors.s.sol $(CONTRACTS)
	forge script $<

$(ABI): clients/ts/scripts/generate-abi.mjs $(CONTRACTS)
	node $<

$(GAS): benchmarks/update-snapshot.sh benchmarks/run.py benchmarks/ballast.txt $(CONTRACTS)
	$<
