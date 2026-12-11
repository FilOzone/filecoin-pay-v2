# AGENTS.md

Instructions for coding agents and contributors working in this repository.

## Project

Filecoin Pay v2 is a payments contract for Filecoin, written in Solidity with Foundry.
The repository also holds a TypeScript client in `clients/ts` and gas benchmarks in `benchmarks`.
The contract is in development and not deployed.

## Layout

| Path | Contents |
|---|---|
| `src/FilecoinPayV2.sol` | the contract |
| `src/lib/` | script opcodes and builder, permissions, storage layout |
| `test/` | Foundry tests |
| `script/*.s.sol` | generators for the files in `vectors/` |
| `vectors/` | generated; the client tests read them |
| `clients/ts/` | the TypeScript client, `@filoz/filecoin-pay-v2` |
| `benchmarks/` | Filecoin gas benchmark; writes `.filecoin-gas-snapshot` |

## Commands

Contract, from the repository root, with Foundry v1.10.1:

```bash
forge build
forge test
forge fmt --check
forge lint --deny=notes
```

Client, from `clients/ts`, with Node 22 or later and the pnpm version named in `package.json`:

```bash
pnpm install --frozen-lockfile
pnpm lint
pnpm typecheck
pnpm build
pnpm test
pnpm check:package
```

## After a change

CI fails when a generated file is out of step with its source.
Regenerate and commit the result in the same pull request.

| You changed | Run | It updates |
|---|---|---|
| anything in `src/` or `script/` | `make vectors` | `vectors/` |
| the contract's ABI: a function, event or error | `make abi` | `clients/ts/src/abi/generated.ts` |
| anything that changes gas, including the `test/` mocks the benchmark deploys | `make gas` | `.filecoin-gas-snapshot` |

Then check what moved:

```bash
git status --short vectors clients/ts/src/abi .filecoin-gas-snapshot
```

Do not edit these generated files by hand.
The vector scripts run as a dry run only and refuse to broadcast.

### The gas snapshot

`make gas` starts its own [`fvm-anvil`](https://github.com/Kubuxu/fvm-anvil) node, runs the benchmark against it, and stops it.
The benchmark measures from genesis state, so a node that has already run it would inflate every number; starting a fresh one each time rules that out.
It refuses to run when a node already answers on the port.

Build the node once, at the revision `.github/workflows/gas.yml` pins as `FVM_ANVIL_REV`.
It needs a Rust toolchain.

```bash
git clone https://github.com/Kubuxu/fvm-anvil ~/fvm-anvil
cd ~/fvm-anvil
git checkout --detach <FVM_ANVIL_REV>
cargo build --release -p fvm-anvil
```

`make gas` looks for the node at `~/fvm-anvil/target/release/fvm-anvil`.
For another location or port, pass `FVM_ANVIL=<path>` or `GAS_PORT=<port>`.
[`benchmarks/README.md`](benchmarks/README.md) has the details.

### New operations and permissions

Adding or renumbering a script operation or a permission bit also needs:

- a name and a case for it in `script/ScriptVectors.s.sol`;
- the operation table, builder method and description in `clients/ts/src/script/`;
- the constants in `clients/ts/src/constants.ts`;
- the table in `clients/ts/README.md`.

## Conventions

- Commit messages follow Conventional Commits, for example `fix(rails): validate token in terminateRail`.
- Markdown has one sentence per line, which keeps diffs readable.
- Explain a change in the pull request, not in the source.

### Comments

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
