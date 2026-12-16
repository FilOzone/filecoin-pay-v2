# Filecoin Pay v2

The payments contract of Filecoin Onchain Cloud.
Clients deposit tokens and pay storage providers through rails: streams of payment run by an app, the operator.

> [!WARNING]
> In development and not deployed.
> The contract, its interfaces and the client library are still changing.

v2 is a new contract, not an upgrade of [Filecoin Pay v1](https://github.com/FilOzone/filecoin-pay).
It keeps the contract small: Pay holds the money and moves it, and the operator holds the rules.

## What is here

| Path | Contents |
|---|---|
| [`src/`](src) | the contract, `FilecoinPayV2.sol`, its libraries and the fee `Auction` |
| [`test/`](test) | Foundry tests |
| [`script/`](script), [`vectors/`](vectors) | scripts that generate test vectors from the contract, and their output |
| [`clients/ts/`](clients/ts) | TypeScript client to build, decode and describe scripts, and to read state from storage. |
| [`clients/go/`](clients/go) | Go client to read state from storage, and the contract ABI. |
| [`benchmarks/`](benchmarks) | Filecoin gas measurements |

## Build and test

Requires [Foundry](https://getfoundry.sh) v1.10.1.

```bash
git clone --recurse-submodules https://github.com/FilOzone/filecoin-pay-v2
cd filecoin-pay-v2

forge build
forge test
```

The TypeScript and Go clients have their own instructions in [`clients/ts/README.md`](clients/ts/README.md) and [`clients/go/README.md`](clients/go/README.md).

## Generated files

Three sets of files are generated from the contract, and CI fails when they are out of step with it.
After changing the contract, regenerate them and commit the result:

```bash
make vectors   # vectors/, the test vectors the clients check against
make abi       # the TypeScript and Go clients' copies of the ABI
make gas       # .filecoin-gas-snapshot
```

`make gas` needs a local [`fvm-anvil`](https://github.com/Kubuxu/fvm-anvil) node; [`benchmarks/README.md`](benchmarks/README.md) explains how to build it.

## Documentation

- This page is the overview.
  The detailed manual, covering the architecture, the open questions and a glossary, is being drafted in [#41](https://github.com/FilOzone/filecoin-pay-v2/pull/41).
- Integration work is tracked in [#9](https://github.com/FilOzone/filecoin-pay-v2/issues/9).

## License

Dual-licensed under Apache-2.0 or MIT.
See [`LICENSE.md`](LICENSE.md).
