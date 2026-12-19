# Glossary

Terms used in this repository and in [architecture.md](architecture.md), grouped by topic.

## The system

| Term | Meaning |
|---|---|
| **Filecoin Pay** (Pay) | The payments contract of Filecoin Onchain Cloud. Payers deposit tokens and pay recipients through rails. |
| **v1 / v2** | v1 (`FilecoinPayV1`, in `FilOzone/filecoin-pay`) is live on mainnet. v2 (`FilecoinPayV2`, this repository) is a new contract, not an upgrade. |
| **Epoch** | Filecoin block height (`block.number`) advances about once every 30 seconds on mainnet. Epochs with no blocks still count as time passing. Rates are expressed as amounts per epoch. |

## Accounts

| Term | Meaning |
|---|---|
| **Account** | One user's balance of one token inside Pay. Tokens follow ERC-6909; the token id is the token's address, and `0` is native FIL. |
| **Checkpoint** | The stored state of an account: `balance`, `drainRate` and `modifiedEpoch`, packed in one storage slot. The spendable balance is computed from it. |
| **Drain rate** | The sum of the rates of every rail an account pays. It is how fast the account's balance falls per epoch. |
| **Funded until** | The epoch an account's balance lasts to at its current drain rate. Settlement cannot pass it. |
| **Debt** | After the payer's balance runs out, the payer continues to owe each rail's rate for every subsequent epoch. Those charges remain unpaid until the payer makes another deposit or the rail is terminated. |

## Rails

| Term | Meaning |
|---|---|
| **Rail** | A payment stream from a payer to a recipient, run by an operator. It has a rate, the epoch it is settled up to, and a lockup. |
| **Payer** (`from`) | The account a rail draws from. |
| **Recipient** (payee) | The account a rail pays. For storage, the storage provider. |
| **Operator** | The account that created a rail and controls it, usually an app's contract. It needs the payer's `CREATE_RAIL` permission to open a rail. Not to be confused with an ERC-6909 operator, which is an account holding the `TRANSFER` bit. |
| **Rail id** | `keccak256(operator, payer, token, recipient, nonce)`. It is also the rail's storage slot. A terminated rail's id can be used again. |
| **Nonce** | A `uint64` the operator picks to tell apart rails that share the other four values. Its top bit is `FLAG_CALLBACK`. |
| **Plain rail** | A rail without `FLAG_CALLBACK`. Settled amounts go straight to the recipient. |
| **Callback rail** | A rail with `FLAG_CALLBACK`. Settled amounts go into the lockup, and Pay calls the operator, which returns a script deciding what to pay out and what to return. |
| **Lockup** (`available`) | Funds moved out of the payer's balance and held by a rail. The operator can add to it, release it or pay it out. |

## Payments

| Term | Meaning |
|---|---|
| **Settle** | Charge the amount a rail accrued since it was last settled, up to whichever comes first: the current epoch or the payer's funded until epoch. |
| **Disburse** | Pay an amount from a rail's lockup to its recipient. |
| **Pay** (operation) | Charge an amount to the payer's balance and pay it straight to a rail's recipient, without going through the lockup. |
| **Terminate** | End a rail. It is settled, its lockup is split between recipient and payer, and it is deleted, all in one transaction. |
| **Fee** | The share Pay keeps from every payout to a recipient. It goes to the auction contract. |
| **Auction** | A contract deployed by Pay that sells collected fees for FIL. |

## Permissions and scripts

| Term | Meaning |
|---|---|
| **Permissions** | A bitmask an account grants another account with `authorize`. It says which operations the holder may run on the account's behalf. |
| **Script** | A byte string of operations run in one transaction by `executeScript`. |
| **Opcode** | The first byte of a script operation, saying which operation it is. |
| **Scope** | Permissions passed to `executeScript(scope, script)` to limit what that script may do. |
| **`sudo`** | A script operation that makes subsequent operations run as the other account until a `pop` or `reset`, using only the permissions that account granted the caller. |

## Storage, as one use of Pay

| Term | Meaning |
|---|---|
| **FWSS** | Filecoin Warm Storage Service (`FilOzone/filecoin-services`), an operator and an early adopter of v2. It pays storage providers for data sets they prove with PDP. |
| **Storage provider** (SP) | The party that stores data and is paid for it. |
| **PDP** | Proof of Data Possession, the proofs a storage provider submits to show it still holds the data. |

## Reading and testing

| Term | Meaning |
|---|---|
| **`extsload`** | Reads the raw value of a storage slot: as a function for one slot, or as a script operation to read many slots in one call. Rails and checkpoints are read this way, or with the node's `eth_getStorageAt`. |
| **Vectors** | JSON files in `vectors/`, generated from the contract, that the client libraries test against. |
