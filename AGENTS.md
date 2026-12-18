## Checks

Run what CI runs before calling a change done.

```bash
forge build && forge test && forge fmt --check && forge lint --deny=notes
```

A change under `clients/ts` also runs, from that directory:

```bash
pnpm install --frozen-lockfile && pnpm lint && pnpm typecheck && pnpm build && pnpm test && pnpm check:package
```

A change under `clients/go` also runs, from that directory:

```bash
test -z "$(gofmt -l .)" && go vet ./... && go test ./... && go mod tidy && git diff --exit-code -- go.mod go.sum
```

## Generated files

`vectors/`, `clients/ts/src/abi/generated.ts`, `clients/go/payabi/FilecoinPayV2.abi.json` and `.filecoin-gas-snapshot` are generated from the contract, and CI diffs them.
Never edit them by hand.
Regenerate them in the commit that changes their source.

```bash
make vectors
make abi
make gas
```

`make` skips a target whose inputs did not change; `make -B gas` forces it.
`make gas` needs `fvm-anvil` built at the revision `.github/workflows/gas.yml` pins, at `~/fvm-anvil` or wherever `FVM_ANVIL` points.

## Operations and permissions

A new or renumbered op in `src/lib/Script.sol`, or bit in `src/lib/Permissions.sol`, is not done until every copy follows:

- `script/ScriptVectors.s.sol`: its name and a case
- `clients/ts/src/script/`: the op table, the builder method, the description
- `clients/ts/src/constants.ts`
- `clients/ts/README.md`: the op table

## Commits

This project follows the Conventional Commits specification.
All commit messages should be structured as follows:

```
<type>[optional scope]: <description>

[optional body]
```

## Markdown

One sentence per line, so a diff shows the sentence that changed.

## Comments

Self-documenting code. Comment only what the code cannot state — an invariant, a non-obvious
reason, a layout that must not drift — and do it tersely. Prefer a named `error` to a sentence
explaining an unnamed one. Explain the change in the PR, not the source.

Cut; the `error` already says it:

```solidity
// A token id with any bit set above 160 is not an address, so no asset backs it.
// deriveRail hashes only the low 20 bytes of token, so such an id aliases the
// rail for its truncated value while accounts[] keys on the full uint256.
vm.expectRevert(FilecoinPayV2.InvalidToken.selector);
```

Keep; not recoverable from the code:

```solidity
// preimage [12,96): operator(20) from(20) token(20) recipient(20) nonce(4)
// offsets strictly decrease, so each store overwrites the zero padding of the previous one
```
