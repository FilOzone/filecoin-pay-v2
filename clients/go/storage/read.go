package storage

import (
	"context"
	"fmt"
	"math/big"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"

	"github.com/FilOzone/filecoin-pay-v2/clients/go/payabi"
)

// opExtsload is EXTSLOAD in src/lib/Script.sol.
const opExtsload = 27

// Client is the part of an Ethereum RPC client the readers use. *ethclient.Client satisfies it.
type Client interface {
	StorageAt(ctx context.Context, account common.Address, key common.Hash, blockNumber *big.Int) ([]byte, error)
	CallContract(ctx context.Context, msg ethereum.CallMsg, blockNumber *big.Int) ([]byte, error)
	BlockNumber(ctx context.Context) (uint64, error)
}

// ReadCheckpoint reads the stored balance checkpoint of owner for token with one eth_getStorageAt.
// A nil block reads the latest.
func ReadCheckpoint(ctx context.Context, client Client, contract, owner, token common.Address, block *big.Int) (Checkpoint, error) {
	word, err := readSlot(ctx, client, contract, AccountSlot(owner, token), block)
	if err != nil {
		return Checkpoint{}, err
	}
	return UnpackCheckpoint(word), nil
}

// ReadPermissions reads the permission bits owner granted operator with one eth_getStorageAt.
// A nil block reads the latest.
func ReadPermissions(ctx context.Context, client Client, contract, owner, operator common.Address, block *big.Int) (*big.Int, error) {
	word, err := readSlot(ctx, client, contract, PermissionsSlot(owner, operator), block)
	if err != nil {
		return nil, err
	}
	return word.Big(), nil
}

// ReadRail reads the stored state of a rail with one eth_getStorageAt. A nil block reads the latest.
func ReadRail(ctx context.Context, client Client, contract common.Address, key RailKey, block *big.Int) (Rail, error) {
	word, err := readSlot(ctx, client, contract, RailID(key), block)
	if err != nil {
		return Rail{}, err
	}
	return UnpackRail(word), nil
}

// ReadAccountState reads the checkpoint of owner for token and projects it to the block it was read at.
// A nil block fetches the latest block number first and pins the read to it.
func ReadAccountState(ctx context.Context, client Client, contract, owner, token common.Address, block *big.Int) (AccountState, error) {
	block, err := pinBlock(ctx, client, block)
	if err != nil {
		return AccountState{}, err
	}
	word, err := readSlot(ctx, client, contract, AccountSlot(owner, token), block)
	if err != nil {
		return AccountState{}, err
	}
	return AccountStateAt(UnpackCheckpoint(word), block)
}

// ReadSlots reads several storage words at one block with one eth_call to executeScript, one extsload
// op per slot. A nil block fetches the latest block number first and pins the call to it.
// An empty list makes no request.
func ReadSlots(ctx context.Context, client Client, contract common.Address, slots []common.Hash, block *big.Int) ([]common.Hash, error) {
	if len(slots) == 0 {
		return nil, nil
	}
	data, err := payabi.FilecoinPayV2.Pack("executeScript", extsloadScript(slots))
	if err != nil {
		return nil, fmt.Errorf("pack executeScript: %w", err)
	}
	block, err = pinBlock(ctx, client, block)
	if err != nil {
		return nil, err
	}
	out, err := client.CallContract(ctx, ethereum.CallMsg{To: &contract, Data: data}, block)
	if err != nil {
		return nil, fmt.Errorf("call executeScript: %w", err)
	}
	result, err := payabi.FilecoinPayV2.Unpack("executeScript", out)
	if err != nil {
		return nil, fmt.Errorf("%w: unpack executeScript result: %v", ErrStorage, err)
	}
	words := result[0].([][32]byte)
	if len(words) != len(slots) {
		return nil, fmt.Errorf("%w: expected %d storage words, got %d", ErrStorage, len(slots), len(words))
	}
	hashes := make([]common.Hash, len(words))
	for i, word := range words {
		hashes[i] = word
	}
	return hashes, nil
}

// ReadAccountStates reads the state of the accounts of owner for each token with one ReadSlots, in
// the order of tokens. A nil block fetches the latest block number once. An empty list makes no request.
func ReadAccountStates(ctx context.Context, client Client, contract, owner common.Address, tokens []common.Address, block *big.Int) ([]AccountState, error) {
	if len(tokens) == 0 {
		return nil, nil
	}
	slots := make([]common.Hash, len(tokens))
	for i, token := range tokens {
		slots[i] = AccountSlot(owner, token)
	}
	block, err := pinBlock(ctx, client, block)
	if err != nil {
		return nil, err
	}
	words, err := ReadSlots(ctx, client, contract, slots, block)
	if err != nil {
		return nil, err
	}
	states := make([]AccountState, len(words))
	for i, word := range words {
		if states[i], err = AccountStateAt(UnpackCheckpoint(word), block); err != nil {
			return nil, err
		}
	}
	return states, nil
}

func readSlot(ctx context.Context, client Client, contract common.Address, slot common.Hash, block *big.Int) (common.Hash, error) {
	raw, err := client.StorageAt(ctx, contract, slot, block)
	if err != nil {
		return common.Hash{}, fmt.Errorf("read slot %s: %w", slot, err)
	}
	if len(raw) > common.HashLength {
		return common.Hash{}, fmt.Errorf("%w: word at slot %s is %d bytes, want at most 32", ErrStorage, slot, len(raw))
	}
	// Nodes may answer an empty slot with a short value; BytesToHash left-pads it.
	return common.BytesToHash(raw), nil
}

func pinBlock(ctx context.Context, client Client, block *big.Int) (*big.Int, error) {
	if block != nil {
		return block, nil
	}
	n, err := client.BlockNumber(ctx)
	if err != nil {
		return nil, fmt.Errorf("read block number: %w", err)
	}
	return new(big.Int).SetUint64(n), nil
}

func extsloadScript(slots []common.Hash) []byte {
	script := make([]byte, 0, len(slots)*(1+common.HashLength))
	for _, slot := range slots {
		script = append(append(script, opExtsload), slot[:]...)
	}
	return script
}
