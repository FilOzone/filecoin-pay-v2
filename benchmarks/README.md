# Filecoin gas benchmark

Filecoin charges FVM gas, which prices actor state-tree access rather than EVM opcodes.
EVM gas therefore does not rank Filecoin costs, and `forge test` measures only EVM gas.
This benchmark replays the operations the tests exercise as real transactions and records what the node charges.

[`run.py`](run.py) is node-agnostic: `gasUsed` is EVM gas against `anvil` and Filecoin gas against [`fvm-anvil`](https://github.com/Kubuxu/fvm-anvil).
Both nodes derive their accounts from the standard development mnemonic, so one script produces both columns.
Against `fvm-anvil` it also records `filecoin_getGasBreakdown` and the full `filecoin_getGasTrace`, aggregated by ref-FVM charge name.
[`report.py`](report.py) prints the comparison tables from the two result files.

`gasUsed` is per transaction and includes message and calldata overhead, so these numbers compare to each other but not to the inner-call figure in `snapshots/executeScript.json`.

## Ballast

A message that writes into a nearly empty state tree commits far fewer bytes than the same message against a contract in use, so the runner prefills 2048 accounts before measuring anything.

`fvm-anvil` keeps EVM storage in a KAMT keyed on the unhashed big-endian slot, five bits per level, one entry per bucket.
Two levels of five bits is 1024 buckets, and [`ballast.py`](ballast.py) puts exactly two accounts in each.
Covering every bucket is the point: a new slot anywhere in the key space lands in a populated one, so a measured write walks the same three nodes wherever keccak puts it, and rail storage benefits as much as account storage.

Keccak decides which owner lands where, so covering all 1024 buckets takes 12,633 candidates to yield 2048.
That search runs once and its result is the owner list in [`ballast.txt`](ballast.txt).

The first owner is funded by a real `depositTo`, which proves the recorded slots still match the contract's layout.
The other 2047 are written with `anvil_setStorageAt`, since 2048 transactions take over a minute to leave the same bytes behind.
A plain deposit writes the balance word and nothing else, so each patched word is what the transaction would have written; the contract is then credited the balances that were not deposited.

The ballast covers `FilecoinPayV2` only.
`MockERC20` stands in for a real token and keeps a nearly empty tree, so the `setup:` rows and the ERC-20 half of `executeScript` are still measured against one.
`WFIL` is written to its mainnet address with `anvil_setCode`, because the constructor records that address and nothing deploys it, and it keeps a nearly empty tree for the same reason.
`auction:unwrap` therefore prices the `withdraw` entry point as another contract's frame reaches it, against a token actor that is barely populated.

## Isolation

Filecoin gas depends on the storage a message commits, so measuring a sequence linearly would charge each operation for whatever its predecessors wrote.
The runner instead snapshots the state after deployment, funding, and prefill, then measures each operation from that baseline, replaying only its own prerequisites and reverting afterwards.
`evm_revert` restores the state root, epoch, and nonces: `authorize(bob, ALL)` measures 18,804,913 both at the start of a run and after 21 other transactions have executed and been reverted.

A measurement is independent of other operations, not of its own prerequisites.
`executeScript/terminateRailBy` must settle a rail that exists, so it is measured over the storage `executeScript/createRail` and `executeScript/modifyRate` wrote, and each step records what it replayed in `prerequisites`.

`--cumulative` measures one linear run instead, and currently reproduces the isolated numbers exactly on every step.
That is a property of the prefilled tree rather than a guarantee: a new slot changes only a leaf, and the interior nodes above it hold fixed-size links.
Isolation stays the default because it enforces that independence rather than relying on it.

## Updating the snapshot

[`.filecoin-gas-snapshot`](../.filecoin-gas-snapshot) is the checked-in record, one sorted `sequence:operation (gas: n)` line per measurement in the shape of forge's `.gas-snapshot`.
[`diff-snapshot.py`](diff-snapshot.py) groups that diff by delta, and pairs measurements by name, so a step that was renamed reads as a removal beside an unrelated addition and its delta is lost.
Pass `--rename 'old name=new name'` once per renamed step to report it as a delta instead; a rename that takes over a name already in the snapshot reports the displaced measurement as removed, since the change dropped what that name used to mean.
Regenerate it whenever a change could move Filecoin gas, so the pull request carries the delta as a line diff.

Every state-changing external method has a row, every restored [`OperatorLibrary`](../src/lib/Operator.sol) call has the `executeScript/` row carrying the script it builds, and every opcode in [`src/lib/Script.sol`](../src/lib/Script.sol) appears in at least one `executeScript` row, so a new method, call or op needs a step here before its gas is tracked.
An `executeScript/` row named after one of those calls sends exactly the bytes the library sends, which for the native token is the rail prefix and the op alone, with no SETTOKEN.
The operator a library call authenticates as is its own caller, so these rows carry no extra frame over the entry points they replace, except the three the mock operator forwards.
The script steps group several ops each (`moveOps`, `rateOps`, `lockupOps`, `settleReset`) instead of one op per row, because the runner replays every predecessor of each measured step, so a sequence of n steps costs about n²/2 transactions.
A step has to write something no earlier step already wrote: a message that rewrites a value already in place commits no blocks and prices nothing, which is worth about 14M here.

Build the node once, in the `fvm-anvil` checkout:

```bash
cargo build --release -p fvm-anvil
```

Then, for each update:

```bash
forge build                                # the runner deploys these artifacts
target/release/fvm-anvil --port 18546      # in the fvm-anvil checkout, own terminal

benchmarks/run.py --rpc-url http://127.0.0.1:18546 \
  --output benchmarks/results/filecoin-gas.json
git diff .filecoin-gas-snapshot
```

Restart the node first.
The runner prefills from genesis state and cannot undo storage a previous run left behind, which would inflate every number.
Do not pass `--cumulative`; it deliberately does not write the snapshot.

[`.github/workflows/gas.yml`](../.github/workflows/gas.yml) runs this same regeneration on every push and pull request and fails if the result differs from the committed file.
It pins the `fvm-anvil` revision, because the ref-FVM and builtin-actor versions set every number, so bumping that pin and committing the regenerated snapshot belong in one change.
The job runs on `ubuntu-latest`, which is therefore the environment the committed snapshot has to match.

An unexpected diff more often means the environment moved than the code.
The `fvm-anvil` revision, network version, actor bundle, solc version, and optimizer settings all shift every number, and `benchmarks/results/filecoin-gas.json` records the ones a run used.

`ballast.txt` is regenerated with `benchmarks/ballast.py`, taking about ten seconds, and only when the storage layout of `users` moves or the ballast parameters change.
A stale file cannot quietly weaken the measurement: the runner rejects an owner list that no longer covers the buckets evenly, and the opening `depositTo` fails if the recorded slots no longer match the contract.

## Regenerating the tables

The tables `report.py` prints also need the EVM column, from the same runner against `anvil`:

```bash
target/release/fvm-anvil --port 18546      # own terminal, freshly started
anvil --port 18545 --silent                # own terminal

benchmarks/run.py --rpc-url http://127.0.0.1:18546 \
  --output benchmarks/results/filecoin-gas.json
benchmarks/run.py --rpc-url http://127.0.0.1:18545 \
  --output benchmarks/results/evm-gas.json
benchmarks/report.py
```

The `anvil` run measures EVM gas, which `forge snapshot --isolate` already records, so it leaves the snapshot file alone.
Everything under `benchmarks/results/` is generated and is not checked in.

## Results

[`.filecoin-gas-snapshot`](../.filecoin-gas-snapshot) carries the Filecoin gas of every step, one line each, and [`.github/workflows/gas.yml`](../.github/workflows/gas.yml) fails when it drifts.

`report.py` renders the EVM column, the EVM-to-Filecoin ratio, and the per-step charge shares from `benchmarks/results/filecoin-gas.json` and `benchmarks/results/evm-gas.json`, which the two runs above produce and which are not checked in.
Regenerate those to read the comparison tables.

The sequences mirror `test/Auth.t.sol`, `test/ERC6909.t.sol`, `test/Rail.t.sol`, and `test/Callbacks.t.sol`.
The seven deployment and funding steps precede the prefill and the baseline snapshot, so they are measured linearly against an empty tree.
Every other operation is measured from the baseline, with 2048 accounts already present.

## Findings

An op costs far less inside a script than as a send of its own, so what an operator batches decides whether `OperatorLibrary` is dearer than the methods it replaced.
`executeScript/rateAndLockup` is 44,686,390 for the reprice and the lockup change that `executeScript/modifyRate (accrued)` and `executeScript/lock` send one each for 71,779,968.
The `LOCK` the batch adds costs 416,761, a sixty-sixth of the 27,510,339 the same op costs as its own send, because a send pays the wasm instance, the body fetch and the message again.

## Findings from the external-method run

These were taken against `fvm-anvil` `0fafabd` (network version 28, builtin actors 18.0.0) and `anvil` v1.9.0, before the callback rows were added and while the rail operations were still external methods, so the spans they quote cover that run's operations only and name its rows.

Filecoin gas is 378-916x EVM gas for the `FilecoinPayV2` operations, and the multiple is largest where EVM gas is smallest: `unlock` and `lock`, the two cheapest calls in EVM gas, carry two of the three largest multiples.
Across the nine rail operations EVM gas spans 33k-55k and Filecoin gas 18.7M-34.6M, comparable spreads in different orders.
`unlock` is the cheapest rail operation in EVM gas and the fifth cheapest in Filecoin gas; `settleRail` is the dearest in EVM gas and only the third dearest in Filecoin gas.

State-tree access is 78.1% to 83.4% of every `FilecoinPayV2` call and EVM interpretation never exceeds 14.0%, so removing opcodes moves at most the `wasm` slice.
What a message pays is set by how many distinct KAMT buckets it writes into, because each one costs a walk of fixed-size interior nodes.
An operation writing one slot commits three KAMT nodes, one writing two commits five, and `transferFrom`, which writes a balance, an allowance, and a second balance, commits seven: a root, then a level-one node and a leaf per branch.
`terminateRail` writes three slots but commits six rather than seven, two of them falling in the same level-one subtree.
Co-locating state that is written together is therefore worth more than shrinking it.

`block_persist_storage` charges 334,000 gas per committed block plus 3,340 per byte, and `block_persist_compute` another 172,000 per block.
A single-slot write commits four blocks totalling about 3.5 KB, against two blocks of about 200 bytes on an empty tree, which is why the same operations cost 2.5-5.9x less there.
The `anvil` column is identical with and without the 2048 prefilled accounts, because EVM gas does not price the size of the actor's committed storage.
That is why measuring in EVM gas never surfaced any of this.
