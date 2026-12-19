# Filecoin Pay v2 architecture

> [!NOTE]
> This is a working draft, kept up to date as the design moves.
> It describes `main` at `5eeecea`, checked on Dec 18, 2026.
> Where it and the code disagree, the code is right: please check against `src/` and comment on the pull request.

Terms are defined in the [glossary](glossary.md).

## What it is

Filecoin Pay is the payments contract of Filecoin Onchain Cloud.
Payers deposit tokens and pay recipients through rails: streams of payment managed by an app, the operator.
FWSS (`FilOzone/filecoin-services`) is one such operator, and an early adopter of v2.

v2 is a new contract.
It does not upgrade v1, and existing v1 rails are not migrated: they stay on v1 until they end, and new rails use v2.
Every integration has to handle both.

One idea runs through the design: **Pay holds the money and moves it; the app holds the rules.**
Most of what v1 built in (lockup periods, validators, commission, notice on termination) moved out of Pay and into the operator.
Contract size and Filecoin gas drive many choices: every call loads the whole bytecode and storage writes dominate cost, so Pay is kept small.

## Main flows

The diagrams use Warm Storage (FWSS) as the operator, as one example of an app; any operator works the same way.
Every operator action is a script run with `executeScript`; see [Scripts](#scripts).

### Funding and allowing an app

```mermaid
sequenceDiagram
    actor Payer
    participant Token as USDFC
    participant Pay as Filecoin Pay v2
    Payer->>Token: approve(Pay, amount)
    Payer->>Pay: deposit(token, amount)
    Pay->>Token: transferFrom(payer, Pay, amount)
    Pay-->>Payer: Transfer event, balance credited
    Payer->>Pay: authorize(FWSS, CREATE_RAIL)
    Pay-->>Payer: Authorized event
```

FIL needs no approval: `deposit()` with value, or FIL sent with `executeScript`, is deposited first.
`deposit` and `authorize` can also run together in one script.

### Opening a rail

```mermaid
sequenceDiagram
    actor Payer
    participant FWSS as FWSS (operator)
    participant Pay as Filecoin Pay v2
    Payer->>FWSS: create a data set
    FWSS->>Pay: executeScript(createRail)
    Pay->>Pay: check the payer granted FWSS CREATE_RAIL
    Pay-->>FWSS: RailCreated event
    Payer->>FWSS: add pieces
    FWSS->>Pay: executeScript(setRate, lock)
    Pay-->>FWSS: RailRateSet event
    Note over Pay: the rail drains the payer's balance at its rate,<br/>and the locked amount moves from the balance onto the rail
```

### Settling a callback rail

```mermaid
sequenceDiagram
    actor Anyone
    participant Pay as Filecoin Pay v2
    participant FWSS as FWSS (operator)
    participant Auction
    actor Recipient
    Anyone->>Pay: settleRail(operator, payer, recipient, nonce, token)
    Pay->>Pay: move the accrued amount from the payer's balance into the rail
    Pay-->>Anyone: RailSettled event
    Pay->>FWSS: IRailV2.settleRail(railId, ...)
    FWSS-->>Pay: script, for example disburse(6), unlock(2)
    Pay->>Auction: fee on the 6
    Pay->>Recipient: the 6 less the fee
    Pay-->>Anyone: RailDisbursed event
    Pay->>Pay: unlock 2 back to the payer
```

On a plain rail there is no callback: settling pays the recipient directly, less the fee.

### Ending a rail

```mermaid
sequenceDiagram
    actor Payer
    participant FWSS as FWSS (operator)
    participant Pay as Filecoin Pay v2
    actor Recipient
    alt the operator ends it
        FWSS->>Pay: executeScript(terminateRail)
        Pay->>FWSS: settle to now, with the callback
        Pay->>Recipient: the lockup, up to the unpaid debt
        Pay->>Pay: the rest of the lockup back to the payer
    else the payer ends it
        Payer->>Pay: executeScript(terminateRailBy FWSS)
        Pay->>Recipient: settle to now, without the callback
        Pay->>Recipient: all of the lockup
    end
    Pay->>Pay: delete the rail
    Pay-->>Recipient: RailTerminated event
```

An operator usually ends a rail as part of its own rules, such as FWSS's `terminateService`; see [Termination](#termination).

## Accounts

Each user has one balance per token, following [ERC-6909](https://eips.ethereum.org/EIPS/eip-6909).
The token id is the token's address, and `0` is native FIL.

An account's state is one storage slot, the checkpoint:

| Field | Type | Meaning |
|---|---|---|
| `balance` | `uint128` | the balance as of `modifiedEpoch` |
| `drainRate` | `uint88` | the sum of the rates of the rails this account pays |
| `modifiedEpoch` | `uint40` | when the checkpoint was last written |

Nothing is written as time passes.
The current values are computed:

```
spendable balance = max(0, balance − drainRate × (now − modifiedEpoch))
funded until      = modifiedEpoch + balance / drainRate
```

`balanceOf` returns the spendable balance.
The checkpoint is rewritten when a rate changes, a rail is terminated, or the balance is debited.
A deposit after the balance ran out pays the arrears first.

## Rails

A rail is identified by `keccak256(operator, payer, token, recipient, nonce)`, and that hash is its storage slot.
There is no rail counter.
Pay derives the rail from the address that calls it, so an operator can only act on its own rails.

| Field | Type | Meaning |
|---|---|---|
| `incomingRate` | `uint88` | what the rail charges the payer per epoch |
| `settledUpTo` | `uint40` | the epoch the rail is settled to; zero means the rail does not exist |
| `available` | `uint128` | the rail's lockup |

The operator opens a rail with the `createRail` script operation, which needs the payer's `CREATE_RAIL` permission.
After that the operator can change the rate, lock and unlock funds, pay out, and terminate.
All of these are script operations: `settleRail` is the only rail function that is also a direct call ([#50](https://github.com/FilOzone/filecoin-pay-v2/pull/50) removed the others).
Revoking the permission prevents creating new rails, but the operator can still manage existing ones.

Because the payer and recipient are part of the id, a rail cannot change either.
A new payer or recipient means a new rail.

### Lockup

`lock` moves funds from the payer's spendable balance into the rail's `available`; `unlock` moves them back.
Streaming payments drain the payer's balance, not the lockup.
Pay attaches no meaning to the amount: how much to lock and for how long is the operator's choice.
FWSS, for example, locks 30 days of the rate.

### Settlement

`settleRail` can be called by anyone.
It pays what the rail accrued since `settledUpTo`, up to the current epoch or to where the payer's balance lasts, whichever comes first.

- **Plain rail:** the amount goes to the recipient, less the fee.
- **Callback rail** (`FLAG_CALLBACK` set in the nonce): the amount goes into `available`, and Pay calls `IRailV2.settleRail` on the operator.
  The operator returns a script, for example "disburse 6 to the recipient, unlock 2 to the payer", and Pay runs it.
  This replaces v1's [IValidator](https://github.com/FilOzone/filecoin-pay/blob/2f4c9a3486f8c61d04fff127e6479f7b0483e2e0/src/FilecoinPayV1.sol#L22).

There is no queue of rate changes.
Changing a rate settles the rail to the current epoch first and reverts with `Behind` if the payer cannot cover it.

### One-time payments

`disburse` pays from the rail's lockup.
The `pay` script operation pays from the payer's balance directly.
Both pay the fee.

### Termination

The operator (with the `terminateRail` operation) or the payer (with `terminateRailBy`) can terminate a rail at any time, also while the payer is in debt.
The recipient cannot.
Someone acting for the payer needs the payer's `TERMINATE_RAIL` permission.

Termination happens in one transaction:

1. **Settle to the current epoch.**
   - The operator terminates: as any settlement.
     On a callback rail the operator's callback runs.
   - The payer terminates: the accrued amount goes straight to the recipient, also on a callback rail.
     The operator is not called, so nothing can stop a payer from leaving.
2. **Split the lockup.**

   | Who terminates | The lockup goes to |
   |---|---|
   | The payer | the recipient, all of it |
   | The operator | the recipient up to the unpaid debt; the rest returns to the payer |

3. **Delete the rail** and emit `RailTerminated(railId, terminator)`.

Things to know:

- There is no notice period and no end date.
  Any notice, cap or proof check on what leaving costs is the operator's job, using the operations above before it terminates.
- On a callback rail the lockup also contains settled amounts the operator is still holding.
  A payer's termination pays those to the recipient too.
- A payer who wants the operator to check the last stretch runs `settleRail` and then `terminateRailBy` in one script.
  The lockup still goes to the recipient.
- The operator is not notified when a payer terminates.
  It finds out by reading the rail and seeing it is gone.
- If an operator's callback replaces the rail while it is being terminated, and the payer cannot pay up to the new rail's start, the termination reverts with `Behind`.

## Fees

Every payout from a rail to its recipient (settlement of a plain rail, `disburse`, `pay`, and what termination pays the recipient) is split into a fee and the net amount.

| Token | Fee |
|---|---|
| FIL, WFIL, USDFC | 2% |
| any other token | 4% |

Deposits, withdrawals, transfers and `unlock` pay no fee.
The fee goes to the `Auction` contract, which Pay deploys in its constructor.
The auction sells each token's fees for FIL at a price that decays until someone buys; FIL and WFIL fees are burned directly.
There is no admin and no upgrade path.
See `src/Auction.sol`.

## Permissions

An account grants another account a bitmask with `authorize(operator, permissions)`.

| Bit | Name | Lets the holder |
|---|---|---|
| 0x01 | `DEPOSIT` | deposit from the account's address |
| 0x02 | `WITHDRAW` | withdraw the account's balance |
| 0x04 | `TRANSFER` | move the account's balance to anyone; this is the ERC-6909 operator bit |
| 0x08 | `AUTHORIZE` | grant permissions onward, never more than it holds |
| 0x10 | `CREATE_RAIL` | open rails that draw from the account |
| 0x20 | `TERMINATE_RAIL` | end any rail the account pays, with `terminateRailBy`; the whole lockup goes to that rail's recipient |
| 0x40 | `MODIFY_RAILS` | run the rails the account operates: `createRail`, the rate operations, `lock`, `unlock`, `setAvailable`, `disburse`, `disburseAll`, `pay` and `terminateRail` |

The low four bits cover an account's own balance.
The bits above them cover rails: `CREATE_RAIL` and `TERMINATE_RAIL` are granted by a payer, `MODIFY_RAILS` by an operator.

How the bits are checked:

- **Rail operations are script operations.** A script acts on the rails the caller operates, or for `terminateRailBy` the rails the caller pays.
- **A script** has every permission of its caller unless it is given a scope.
  With a scope, each operation needs its bit in the scope.
- **Under `sudo`**, the script has the bits the other account granted the caller, narrowed by the script's own scope.
- **`CREATE_RAIL`** is read from the payer's grant when a rail opens.
  Revoking it stops new rails and leaves open rails with their operator.
- **`settleRail`** needs no permission.

There are no rate or lockup allowances: a grant is not limited to an amount.

## Scripts

`executeScript(script)` runs a list of operations in one transaction under the caller's permissions.
`executeScript(scope, script)` limits them to `scope`.
Both are payable: FIL sent with the call is deposited first.
Both return the words read by the script's `extsload` operations.

Each operation is one opcode byte followed by fixed-size, tightly packed, big-endian operands.
There are 28 operations:

| Group | Operations |
|---|---|
| Context | `push`, `pop`, `reset`, `sudo`, `setToken` |
| Permissions | `authorize` |
| Rails | `setRail`, `createRail`, `settleRail`, `increaseRate`, `decreaseRate`, `setRate`, `disburseAll`, `disburse`, `pay`, `lock`, `unlock`, `setAvailable`, `terminateRail`, `terminateRailBy` |
| Balances | `withdraw`, `deposit`, `withdrawTo`, `depositTo`, `transfer`, `transferFrom`, `transferAll` |
| Reading | `extsload` |

An opcode that is not in the table reverts with `UnknownOp`.
A script that ends in the middle of an operation reverts with `Truncated`.

A script keeps a context: the account it acts as, the selected token and the selected rail.
`sudo(account)` switches to another account, limited to what that account granted the caller.
`push` and `pop` open and close a block that restores the context.

The opcode numbers and operand sizes are in `src/lib/Script.sol` and in the table in [`clients/ts/README.md`](../clients/ts/README.md).
[`vectors/script.json`](../vectors/script.json) holds encoded examples generated from the contract.

## Events

| Event | Emitted when |
|---|---|
| `Transfer` (ERC-6909) | a deposit, withdrawal or transfer; and twice per rail payout, the fee and the net amount |
| `Approval`, `OperatorSet` (ERC-6909) | `approve`; `setOperator` and `authorize` |
| `Authorized(user, operator, permissions)` | permissions are granted or changed |
| `RailCreated(payer, payee, operator, token, railId, nonce)` | a rail is opened |
| `RailRateSet(railId, rate)` | a rail's rate changes |
| `RailSettled(railId, settledUpTo, amount)` | a settlement advances at least one epoch; `amount` is gross |
| `RailDisbursed(railId, amount)` | any payout from a rail to its recipient; `amount` is before the fee |
| `RailTerminated(railId, terminator)` | a rail is terminated |

`lock`, `unlock`, `setAvailable` and the refund to the payer on termination emit no event.
Balances rebuilt from events alone will drift; read them from state.

## Reading state

Pay has three view functions, from ERC-6909: `balanceOf`, `isOperator` and `allowance`.
Everything else is read from storage: one slot with `eth_getStorageAt` or `extsload(bytes32 slot)`, or many slots in one call with a script of `extsload` operations, which `executeScript` returns ([#47](https://github.com/FilOzone/filecoin-pay-v2/pull/47)).
`users` is the only storage variable, at slot 0.

| Value | Slot | Word, from the low bits |
|---|---|---|
| User base `U` | `keccak256(abi.encode(owner, 0))` | |
| Checkpoint | `keccak256(abi.encode(token, U))` | `balance` 128 bits, `drainRate` 88, `modifiedEpoch` 40 |
| Permissions | `keccak256(abi.encode(operator, U + 1))` | the whole word |
| Rail | the rail id | `incomingRate` 88 bits, `settledUpTo` 40, `available` 128 |

The layout is effectively a public interface.
[`vectors/storage.json`](../vectors/storage.json) is generated from a deployed contract and CI fails if the layout moves.

A payer's rails cannot be listed from the contract.
Rail ids come from `RailCreated` events or an indexer.

## Client libraries

- TypeScript, `@filoz/filecoin-pay-v2` in [`clients/ts`](../clients/ts): a script builder, decoder and plain-English describer, and storage reads, batched through `extsload` operations.
  The package is publishable; releases are set up in [#53](https://github.com/FilOzone/filecoin-pay-v2/pull/53).
- Go: storage reads for Curio, in [#54](https://github.com/FilOzone/filecoin-pay-v2/pull/54) ([#26](https://github.com/FilOzone/filecoin-pay-v2/issues/26)); a Go script builder comes later, when a Go caller needs it.

Both test against the files in `vectors/`.

## Who trusts whom

| Party | What it relies on |
|---|---|
| A payer granting `CREATE_RAIL` | trusts the operator with its whole spendable balance: the operator can set any rate and lock or pay out any amount on its own rails |
| A payer granting `TRANSFER` or `WITHDRAW` | trusts the holder with its whole balance |
| A payer granting `TERMINATE_RAIL` | trusts the holder to end any rail it pays, with every lockup going to the recipients; an app that only stores data for the payer does not need it |
| A payer, about lockups | funds locked on one operator's rail cannot be reached by another operator |
| A recipient | relies on the operator to settle and pay out; it cannot terminate a rail or collect what a callback rail is holding |
| An operator | keeps control of its rails after the payer revokes; cannot stop the payer from terminating |
| An operator granting `MODIFY_RAILS` | trusts the holder with every rail it runs |

## Differences from v1

| | v1 | v2 |
|---|---|---|
| Token standard | custom accounts | ERC-6909 |
| Rail identity | a counter; never reused | a hash of operator, payer, token, recipient and nonce; can repeat after termination |
| Rail state | 13 fields | one slot: rate, settled epoch, lockup |
| Approval | per token: rate allowance, lockup allowance, maximum lockup period | per app: a permission bitmask with no caps |
| Lockup | on the account: rate × lockup period, plus a fixed part | on the rail; amount and period are the operator's choice |
| Accounting | settled on every operation | computed from a checkpoint; written only when needed |
| Rate change | queued, settled segment by segment | settles to the current epoch first; no queue |
| Settlement checks | `IValidator.validatePayment` | callback rails: the operator returns a script |
| One-time payments | from the fixed lockup, consuming allowance | `pay` from the balance or `disburse` from the lockup |
| Termination | operator any time; payer only if fully funded; the validator can veto; payments continue until an end epoch | operator or payer any time; immediate; the rail is deleted |
| Batching | fixed combined functions | any sequence, through `executeScript` |
| Reading state | typed views | three ERC-6909 views, raw storage reads and `extsload` in scripts |
| Fees | 0.5% | 2% or 4% by token |

## In progress

| Pull request | Change |
|---|---|
| [#53](https://github.com/FilOzone/filecoin-pay-v2/pull/53) | Releases of the TypeScript client |
| [#54](https://github.com/FilOzone/filecoin-pay-v2/pull/54) | Go client for storage reads |
| [#55](https://github.com/FilOzone/filecoin-pay-v2/pull/55) | Removes redundant `EXTCODESIZE` checks when unwrapping |

## Open questions

| Question | Where |
|---|---|
| Signed approvals, so a sponsor can fund and approve for a payer without the payer holding FIL; not planned inside Pay for now | [#5](https://github.com/FilOzone/filecoin-pay-v2/issues/5) |
| One-step deposits (permit, ERC-3009) are not part of Pay; a relay contract calling `depositTo` is the suggested route, with an example in `src/examples` | [#49](https://github.com/FilOzone/filecoin-pay-v2/issues/49), [#56](https://github.com/FilOzone/filecoin-pay-v2/pull/56) |
| Funding a rail directly, and separating one app's funds from another's; to be built on top of Pay, with contracts that act as payers | [#7](https://github.com/FilOzone/filecoin-pay-v2/issues/7) (closed) |
| Sponsored data sets | [#8](https://github.com/FilOzone/filecoin-pay-v2/issues/8) |
| A deterministic deployment address, the same on every network; being developed | [#11](https://github.com/FilOzone/filecoin-pay-v2/issues/11) |
| A holder of `AUTHORIZE` can replace a grant, and so remove bits it does not hold | discussed on [#39](https://github.com/FilOzone/filecoin-pay-v2/issues/39), not filed |
| No spending caps: a grant of `CREATE_RAIL` is not limited to an amount | not filed |
| Changing a rail's recipient needs a new rail, and the locked balance has to move with it | not filed |
| If an operator stops answering, the recipient has no way to collect | not filed |
| The refund to the payer and lockup changes emit no events | not filed |
| What ending storage costs a client, and the storage provider's notice | [filecoin-services#700](https://github.com/FilOzone/filecoin-services/issues/700) |

## Integrations

Tracked in [#9](https://github.com/FilOzone/filecoin-pay-v2/issues/9).
Each integration has to support v1 and v2 rails side by side.

| Project | What changes on v2 | Status |
|---|---|---|
| FWSS (`FilOzone/filecoin-services`) | creates and runs rails as operator; answers settlement with a script; holds the termination rules | in progress on the `feat/filecoin-pay-v2` branch, built on Pay `main` ([filecoin-services#669](https://github.com/FilOzone/filecoin-services/issues/669)); termination, including the provider's 30-day notice, in review ([filecoin-services#695](https://github.com/FilOzone/filecoin-services/pull/695), [filecoin-services#704](https://github.com/FilOzone/filecoin-services/pull/704)) |
| `FilOzone/synapse-sdk` | permission bits in place of allowances; deposits without permit; state through storage reads; 256-bit rail ids; rail lists through the Filecoin API | tracked in [synapse-sdk#1233](https://github.com/FilOzone/synapse-sdk/issues/1233) |
| Curio | settles v2 rails with `settleRail`; no target epoch and no rate queue; part of a settlement can be held until proven; reads rails and accounts from storage | tracked in [curio#1743](https://github.com/filecoin-project/curio/issues/1743); needs the Go client ([#54](https://github.com/FilOzone/filecoin-pay-v2/pull/54)) |
| `FilOzone/filecoin-pay-explorer` | a new event set; balances from state; 256-bit rail ids | tracked in [filecoin-pay-explorer#686](https://github.com/FilOzone/filecoin-pay-explorer/issues/686) |
| `FilOzone/indexer` | wider id columns; rails keyed by id, creation block and log index, since ids can repeat | tracked in [indexer#34](https://github.com/FilOzone/indexer/issues/34) |
| `filecoin-project/agents` (Filecoin API and `filecoin` CLI) | v2 rails, history and data set versions in the API; per-version status and costs in the CLI | tracked in [agents#311](https://github.com/filecoin-project/agents/issues/311) |
| `FilOzone/foc-devnet` | Pay v2 deployed next to v1, and an end-to-end test on v2 | tracked in [foc-devnet#274](https://github.com/FilOzone/foc-devnet/issues/274) |

## Source map

| File | Contents |
|---|---|
| `src/FilecoinPayV2.sol` | the contract: accounts, rails, settlement, termination, the script dispatcher |
| `src/Auction.sol` | the fee auction |
| `src/lib/Script.sol` | opcodes and the Solidity script builder |
| `src/lib/ScriptReading.sol` | reading script operands |
| `src/lib/Operator.sol` | scripting helpers for operators |
| `src/lib/Permissions.sol` | permission bits |
| `src/lib/User.sol`, `src/lib/RailId.sol` | storage layout of accounts and rails |
| `src/interfaces/IRail.sol` | optional rail operator callback |
| `src/examples/` | usage examples, such as a one-step deposit relay |
| `script/*.s.sol`, `vectors/` | the vector generators and their output |
| `clients/ts` | the TypeScript client |
