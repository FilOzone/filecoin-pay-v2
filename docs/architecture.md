# Filecoin Pay v2 architecture

> [!NOTE]
> This is a working draft, kept up to date as the design moves.
> It describes `main` at `9f52060`, checked on Dec 18, 2026.
> Where it and the code disagree, the code is right: please check against `src/` and comment on the pull request.

Terms are defined in the [glossary](glossary.md).

## What it is

Filecoin Pay is the payments contract of Filecoin Onchain Cloud.
Payers deposit tokens and pay recipients through rails: streams of payment managed by an app, the operator.
FWSS (`FilOzone/filecoin-services`) is one such operator, and an early adopter of v2.

v2 is a new contract.
It does not upgrade v1, and existing v1 rails are not migrated: they stay on v1 until they end, and new rails use v2.

One idea runs through the design: **Pay holds the money and moves it; the app holds the rules.**
Pay has no lockup periods, validators, commission or termination notice; an operator adds what it needs.
Filecoin gas drives many choices: every call pays for the whole bytecode and storage writes dominate cost, so Pay is kept small.

## Main flows

The diagrams use Warm Storage (FWSS) as the operator, as one example of an app; any operator works the same way.
Every operator action is a script run with `executeScript`; see [Scripts](#scripts).
Events are shown as notes.

### Funding and allowing an app

```mermaid
sequenceDiagram
    actor Payer
    participant Token as USDFC
    participant Pay as Filecoin Pay v2
    Payer->>Token: ERC-20 approve(Pay, amount)
    Payer->>Pay: deposit(token, amount)
    Pay->>Token: transferFrom(payer, Pay, amount)
    Note over Pay: Transfer event, balance credited
    Payer->>Pay: authorize(FWSS, CREATE_RAIL)
    Note over Pay: Authorized event
```

FIL needs no ERC-20 approval: `deposit()` with value, or FIL sent with `executeScript`, is deposited first.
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
    Note over Pay: RailCreated event
    Payer->>FWSS: add pieces
    FWSS->>Pay: executeScript(setRate, lock)
    Note over Pay: RailRateSet event
    Note over Pay: the rail drains the payer's balance at its rate,<br/>and the locked amount moves from the balance onto the rail
```

### Settling a callback rail

```mermaid
sequenceDiagram
    actor Anyone
    participant Pay as Filecoin Pay v2
    participant Rail as Rail (lockup)
    participant FWSS as FWSS (operator)
    participant Auction
    actor Recipient
    actor Payer
    Anyone->>Pay: settleRail(operator, payer, recipient, nonce, token)
    Pay->>Rail: charge the accrued amount to the payer's balance, into the lockup
    Note over Pay: RailSettled event
    Pay->>FWSS: IRailV2.settleRail(railId, ...)
    FWSS-->>Pay: script, e.g. disburse(500), unlock(300)
    Note over Pay: RailDisbursed(railId, 500)
    Rail->>Auction: fee (10)
    Rail->>Recipient: net payment (490)
    Rail->>Payer: unlock (300), back to the payer's Pay balance
```

Amounts are in USDFC, where the fee is 2%.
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
        Note over Pay: RailTerminated event
        Pay->>Recipient: the lockup, up to the unpaid debt
        Pay->>Payer: the rest of the lockup, back to the payer's Pay balance
    else the payer ends it
        Payer->>Pay: executeScript(terminateRailBy FWSS)
        Pay->>Recipient: settle to now, without the callback
        Note over Pay: RailTerminated event
        Pay->>Recipient: all of the lockup
    end
    Pay->>Pay: delete the rail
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
Pay derives the rail from the account a script acts as, so a script only reaches the rails that account operates.
An operator can delegate its rails to another account by granting it `MODIFY_RAILS`, which that account uses through `sudo`.

| Field | Type | Meaning |
|---|---|---|
| `incomingRate` | `uint88` | what the rail charges the payer per epoch |
| `settledUpTo` | `uint40` | the epoch the rail is settled to; zero means the rail does not exist |
| `available` | `uint128` | the rail's lockup |

The operator opens a rail with the `createRail` script operation, which needs the payer's `CREATE_RAIL` permission.
After that the operator can change the rate, lock and unlock funds, pay out, and terminate, all with script operations.
`settleRail` is the only rail function that is also a direct call.
Revoking the permission prevents creating new rails, but the operator can still manage existing ones.

Because the payer and recipient are part of the id, a rail cannot change either.
A new payer or recipient means a new rail.

### Lockup

`lock` moves funds from the payer's spendable balance into the rail's `available`, `unlock` moves them back, and `disburse` pays them to the recipient.
Streaming payments drain the payer's balance.
On a plain rail, settlement pays them to the recipient; on a callback rail, it adds them to the lockup.
Pay attaches no meaning to the amount: how much to lock and for how long is the operator's choice.
FWSS, for example, locks 30 days of the rate.

### Settlement

Settlement is how the recipient gets paid for the stream.
`settleRail` can be called by anyone.
It charges the amount accrued on the rail since `settledUpTo`, up to whichever comes first: the current epoch or the payer's funded until epoch (see [Accounts](#accounts)).

- **Plain rail:** the amount goes to the recipient, less the fee.
- **Callback rail** (`FLAG_CALLBACK` set in the nonce): the amount goes into `available`, and Pay calls `IRailV2.settleRail` on the operator.
  The operator returns a script, for example "disburse 500 to the recipient, unlock 300 to the payer", and Pay runs it.
  This replaces v1's [IValidator](https://github.com/FilOzone/filecoin-pay/blob/2f4c9a3486f8c61d04fff127e6479f7b0483e2e0/src/FilecoinPayV1.sol#L22).

Changing a rate settles the rail to the current epoch first and reverts with `Behind` if the payer cannot cover it.

### One-time payments

`disburse` pays the recipient from the rail's lockup.
The `pay` script operation charges the payer's balance and pays the recipient directly.
Both take the fee.

### Termination

The operator (with the `terminateRail` operation) or the payer (with `terminateRailBy`) can terminate a rail at any time, also while the payer is in debt.
The recipient cannot.
Someone acting for the payer needs the payer's `TERMINATE_RAIL` permission.

Termination happens in one transaction:

1. **Settle to the current epoch**, then emit `RailTerminated(railId, terminator)`.
   - The operator terminates: as any settlement.
     On a callback rail the operator's callback runs.
   - The payer terminates: the accrued amount goes straight to the recipient, also on a callback rail.
     The operator is not called, so nothing can stop a payer from leaving.
2. **Split the lockup.**

   | Who terminates | The lockup goes to |
   |---|---|
   | The payer | the recipient, all of it |
   | The operator | the recipient up to the unpaid debt; the rest returns to the payer |

3. **Delete the rail.**

Things to know:

- There is no notice period and no end date.
  Any notice, cap or proof check on what leaving costs is the operator's job, using the operations above before it terminates.
- On a callback rail the lockup also contains settled amounts the operator is still holding.
  A payer's termination pays those to the recipient too.
- A payer who wants the operator to check the last stretch runs `settleRail` and then `terminateRailBy` in one script.
  The lockup still goes to the recipient.
- The operator is not notified when a payer terminates; it typically learns of the termination off-chain through the `RailTerminated` event.
- If an operator's callback replaces the rail while it is being terminated, and the payer cannot be charged up to the new rail's start, the termination reverts with `Behind`.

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

An account grants or revokes another account's permissions, a bitmask, with `authorize(operator, permissions)`.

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
An ERC-6909 operator (`setOperator`, `isOperator`) is an account holding `TRANSFER`, not a rail operator.

How the bits are checked:

- **Rail operations are script operations.** A script acts on the rails the account it acts as operates, or for `terminateRailBy` the rails that account pays.
- **A script** has every permission of its caller unless it is given a scope.
  With a scope, each operation needs its bit in the scope.
- **Under `sudo`**, the script has the bits the other account granted the caller, narrowed by the script's own scope.
- **`CREATE_RAIL`** is read from the payer's grant when a rail opens.
- **`settleRail`** needs no permission.

Grants have no caps: a grant is not limited to an amount.

## Scripts

A script is a list of operations run in one transaction.
It runs in one of three ways:

| Entry | Runs with |
|---|---|
| `executeScript(script)` | the caller's permissions |
| `executeScript(scope, script)` | the caller's permissions, limited to `scope` |
| the script `IRailV2.settleRail` returns, on a callback rail | every permission of the operator, acting as the operator, with the settled rail selected |

Both `executeScript` functions are payable: FIL sent with the call is deposited first.
They return the words read by the script's `extsload` operations.

Each operation is one opcode byte followed by fixed-size, tightly packed, big-endian operands.
There are 28 operations:

| Group | Operations |
|---|---|
| Context | `push`, `pop`, `reset`, `sudo`, `setToken` |
| Permissions | `authorize` |
| Rails | `setRail`, `createRail`, `settleRail`, `increaseRate`, `decreaseRate`, `setRate`, `disburseAll`, `disburse`, `pay`, `lock`, `unlock`, `setAvailable`, `terminateRail`, `terminateRailBy` |
| Balances | `withdraw`, `deposit`, `withdrawTo`, `depositTo`, `transfer`, `transferFrom`, `transferAll` |
| Reading | `extsload` |

The `transfer` and `transferFrom` operations are the ERC-6909 functions of the same name, run inside a script.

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
Everything else is read from storage: one slot with `eth_getStorageAt` or `extsload(bytes32 slot)`, or many slots in one call with a script of `extsload` operations, which `executeScript` returns.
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

The TypeScript client, `@filoz/filecoin-pay-v2` in [`clients/ts`](../clients/ts), has a script builder, decoder and plain-English describer, and storage reads, batched through `extsload` operations.
It tests against the files in `vectors/`.

## Who trusts whom

| Party | What it relies on |
|---|---|
| A payer granting `CREATE_RAIL` | trusts the operator with its whole spendable balance: the operator can set any rate and lock or pay out any amount on its own rails |
| A payer granting `TRANSFER` | trusts the holder with its whole balance: the holder can move it to anyone |
| A payer granting `WITHDRAW` | lets the holder move its balance out of Pay, but only to the payer's own address |
| A payer granting `DEPOSIT` | lets the holder move tokens from the payer's address into its Pay balance, up to the ERC-20 allowance the payer gave Pay |
| A payer granting `TERMINATE_RAIL` | trusts the holder to end any rail it pays, with every lockup going to the recipients; an app that only stores data for the payer does not need it |
| A payer, about lockups | funds locked on one operator's rail cannot be reached by another operator |
| A recipient | relies on the operator to settle and pay out; it cannot terminate a rail or collect what a callback rail is holding |
| An operator | keeps control of its rails after the payer revokes; cannot stop the payer from terminating |
| An operator granting `MODIFY_RAILS` | trusts the holder with every rail it runs |

## Key differences from v1

What v1 had that v2 removes:

- **Rail approvals with caps.**
  v1 limited each operator by a rate allowance, a lockup allowance and a maximum lockup period.
  v2 has a permission bitmask with no caps.
- **Validators.**
  v1's `IValidator` is replaced by callback rails, where the operator returns a script.
- **Lockup on the account.**
  v1 locked a lockup period's worth of the rate on the account.
  v2 holds the lockup on the rail, and the amount is the operator's choice.
- **The rate change queue.**
  A rate change settles the rail to the current epoch first.
- **Termination notice.**
  v1 kept charging until an end epoch, and a terminated rail waited to be finalized.
  v2 terminates immediately and deletes the rail; there is no terminated-but-not-finalized state.
- **Operator commission.**
- **The rail counter.**
  Rail ids are hashes, and an id can repeat after termination.
- **Typed views.**
  State is read from storage.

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
| `script/` | Forge scripts, such as the vector generators |
| `vectors/` | test vectors generated from the contract |
| `clients/ts` | the TypeScript client |
