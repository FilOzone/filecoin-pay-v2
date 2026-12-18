# Regenerates the files CI checks against the contract.

# what every generated file is compiled from
CONTRACTS := $(shell find src test/mocks -name '*.sol') foundry.toml foundry.lock

ABI := clients/ts/src/abi/generated.ts
GO_ABI := clients/go/payabi/FilecoinPayV2.abi.json
GAS := .filecoin-gas-snapshot

.PHONY: vectors abi gas
.DELETE_ON_ERROR:
vectors: vectors/script.json vectors/storage.json
abi: $(ABI) $(GO_ABI)
gas: $(GAS)

vectors/script.json: script/ScriptVectors.s.sol $(CONTRACTS)
	forge script $<

vectors/storage.json: script/StorageVectors.s.sol $(CONTRACTS)
	forge script $<

$(ABI): clients/ts/scripts/generate-abi.mjs $(CONTRACTS)
	node $<

$(GO_ABI): $(CONTRACTS)
	forge inspect FilecoinPayV2 abi --json > $@

$(GAS): benchmarks/update-snapshot.sh benchmarks/run.py benchmarks/ballast.txt $(CONTRACTS)
	$<
