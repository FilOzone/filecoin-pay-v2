# Filecoin Pay v2 Go client

Reads the state of `FilecoinPayV2` from storage, and exports the contract ABI.
It is read-only: it builds no transactions.
[go-ethereum](https://github.com/ethereum/go-ethereum) is the only dependency.

## Install

```sh
go get github.com/FilOzone/filecoin-pay-v2/clients/go
```

## Usage

```go
import (
	"github.com/FilOzone/filecoin-pay-v2/clients/go/payabi"
	"github.com/FilOzone/filecoin-pay-v2/clients/go/storage"
)

client, err := ethclient.Dial(rpcURL)

// One eth_call at one block, however many slots.
words, err := storage.ReadSlots(ctx, client, filecoinPay, []common.Hash{
	storage.RailID(railKey),
	storage.AccountSlot(payer, usdfc),
}, nil)
rail := storage.UnpackRail(words[0])
checkpoint := storage.UnpackCheckpoint(words[1])

// The spendable balance, runway and debt at the latest block.
state, err := storage.ReadAccountState(ctx, client, filecoinPay, payer, usdfc, nil)

// The ABI, to call the contract with go-ethereum.
data, err := payabi.FilecoinPayV2.Pack("extsload", storage.AccountSlot(payer, usdfc))
```

Rails, balance checkpoints and permissions have no view function, so `storage` computes their slots and unpacks the words.
[`clients/ts/README.md`](../ts/README.md#reading-state) documents the layout and which balance to read.

`ReadCheckpoint`, `ReadPermissions`, `ReadRail` and `ReadAccountState` each use one `eth_getStorageAt`.
`ReadSlots` and `ReadAccountStates` read any number of slots in one `eth_call` to `executeScript`, one `extsload` op per slot.
A nil block reads the latest one.
`ReadSlots`, `ReadAccountState` and `ReadAccountStates` then fetch the latest block number first and pin the read to it; pass a block you already hold to skip that call.
A block on a Filecoin null round makes the read fail on Lotus-based nodes.

The `Client` interface takes only the three methods the readers use, so `*ethclient.Client` and wrappers around it satisfy it.
An error wrapping `storage.ErrStorage` means the node answered with a word that cannot be read, or an epoch before the checkpoint.

`payabi.JSON` is the ABI as `forge inspect` prints it, and `payabi.FilecoinPayV2` is it parsed.
`make abi`, from the repository root, regenerates it.

## Releases

Releases are tagged `clients/go/vX.Y.Z`, the form Go requires for a module in a subdirectory.
