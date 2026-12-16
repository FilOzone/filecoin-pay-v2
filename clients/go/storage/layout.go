// Package storage reads the FilecoinPayV2 state that has no view function from the contract's storage:
// balance checkpoints, rails and permissions.
//
// The layout follows src/lib/User.sol and src/lib/RailId.sol, and the tests check it against
// vectors/storage.json.
package storage

import (
	"encoding/binary"
	"errors"
	"fmt"
	"math/big"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/math"
	"github.com/ethereum/go-ethereum/crypto"
)

// ErrStorage is wrapped by every error for a storage word that cannot be read or projected.
var ErrStorage = errors.New("storage")

// Checkpoint is the stored balance checkpoint of one account, as packed in its slot.
type Checkpoint struct {
	// Balance is the balance as of ModifiedEpoch, including what the account's rails drained since.
	Balance *big.Int
	// DrainRate is the sum of the rates of the rails the account pays, per epoch.
	DrainRate *big.Int
	// ModifiedEpoch is the epoch Balance was last written at.
	ModifiedEpoch uint64
}

// Rail is the stored state of one rail, as packed in its slot.
type Rail struct {
	// IncomingRate is what the rail charges its payer per epoch, before the contract's fee.
	IncomingRate *big.Int
	// SettledUpTo is the epoch the rail is settled up to, zero only for a rail that does not exist.
	SettledUpTo uint64
	// Available is the rail's lockup. With FLAG_CALLBACK it also holds settled amounts not yet disbursed.
	Available *big.Int
	// Exists is whether the rail has been created and not terminated.
	Exists bool
}

// RailKey names a rail. The same parties and token can share several rails, told apart by Nonce.
type RailKey struct {
	// Operator is the app that runs the rail.
	Operator common.Address
	// From is the payer.
	From common.Address
	// Token is the ERC-20 address, or the zero address for native FIL.
	Token common.Address
	// Recipient is the payee.
	Recipient common.Address
	// Nonce includes FLAG_CALLBACK when set.
	Nonce uint64
}

// AccountState is an account at one epoch, derived from its Checkpoint.
type AccountState struct {
	// Balance is the spendable balance at Epoch, equal to the contract's balanceOf at that block.
	Balance *big.Int
	// DrainRate is the sum of the rates of the rails the account pays, per epoch.
	DrainRate *big.Int
	// FundedUntil is the epoch the stored balance lasts to, max uint256 when DrainRate is zero.
	FundedUntil *big.Int
	// Runway is the number of epochs from Epoch to FundedUntil, zero when past it, max uint256 when DrainRate is zero.
	Runway *big.Int
	// Debt is what the rails are owed beyond the stored balance at Epoch, zero while funded.
	Debt *big.Int
	// Epoch is the epoch the state was computed at.
	Epoch *big.Int
}

func userSlot(owner common.Address) common.Hash {
	return crypto.Keccak256Hash(common.LeftPadBytes(owner[:], 32), make([]byte, 32))
}

// AccountSlot returns the slot of the balance checkpoint of owner for token, the zero address for native FIL.
func AccountSlot(owner, token common.Address) common.Hash {
	return crypto.Keccak256Hash(common.LeftPadBytes(token[:], 32), userSlot(owner).Bytes())
}

// PermissionsSlot returns the slot of the permissions owner granted operator.
func PermissionsSlot(owner, operator common.Address) common.Hash {
	authorizations := common.BigToHash(new(big.Int).Add(userSlot(owner).Big(), big.NewInt(1)))
	return crypto.Keccak256Hash(common.LeftPadBytes(operator[:], 32), authorizations.Bytes())
}

// RailID returns the id of a rail, which is also the slot of its state.
func RailID(key RailKey) common.Hash {
	return crypto.Keccak256Hash(
		key.Operator[:], key.From[:], key.Token[:], key.Recipient[:], binary.BigEndian.AppendUint64(nil, key.Nonce),
	)
}

// UnpackCheckpoint unpacks the word at an AccountSlot.
func UnpackCheckpoint(word common.Hash) Checkpoint {
	// modifiedEpoch uint40 | drainRate uint88 | balance uint128
	return Checkpoint{
		Balance:       new(big.Int).SetBytes(word[16:]),
		DrainRate:     new(big.Int).SetBytes(word[5:16]),
		ModifiedEpoch: new(big.Int).SetBytes(word[:5]).Uint64(),
	}
}

// UnpackRail unpacks the word at a RailID. A zero word is a rail that does not exist.
func UnpackRail(word common.Hash) Rail {
	// available uint128 | settledUpTo uint40 | incomingRate uint88
	settledUpTo := new(big.Int).SetBytes(word[16:21]).Uint64()
	return Rail{
		IncomingRate: new(big.Int).SetBytes(word[21:]),
		SettledUpTo:  settledUpTo,
		Available:    new(big.Int).SetBytes(word[:16]),
		Exists:       settledUpTo != 0,
	}
}

// AccountStateAt projects a checkpoint to epoch. It returns an ErrStorage error if epoch is before
// the checkpoint's ModifiedEpoch.
func AccountStateAt(c Checkpoint, epoch *big.Int) (AccountState, error) {
	modified := new(big.Int).SetUint64(c.ModifiedEpoch)
	if epoch.Cmp(modified) < 0 {
		return AccountState{}, fmt.Errorf("%w: epoch %s is before the checkpoint's modifiedEpoch %d", ErrStorage, epoch, c.ModifiedEpoch)
	}
	drained := new(big.Int).Mul(c.DrainRate, new(big.Int).Sub(epoch, modified))
	s := AccountState{
		Balance:   new(big.Int),
		DrainRate: new(big.Int).Set(c.DrainRate),
		Debt:      new(big.Int),
		Epoch:     new(big.Int).Set(epoch),
	}
	if drained.Cmp(c.Balance) < 0 {
		s.Balance.Sub(c.Balance, drained)
	} else {
		s.Debt.Sub(drained, c.Balance)
	}
	if c.DrainRate.Sign() == 0 {
		s.FundedUntil = new(big.Int).Set(math.MaxBig256)
		s.Runway = new(big.Int).Set(math.MaxBig256)
		return s, nil
	}
	s.FundedUntil = new(big.Int).Add(modified, new(big.Int).Div(c.Balance, c.DrainRate))
	s.Runway = new(big.Int)
	if s.FundedUntil.Cmp(epoch) > 0 {
		s.Runway.Sub(s.FundedUntil, epoch)
	}
	return s, nil
}
