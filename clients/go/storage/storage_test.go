package storage

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"math/big"
	"os"
	"reflect"
	"testing"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/math"

	"github.com/FilOzone/filecoin-pay-v2/clients/go/payabi"
)

type checkpointVector struct {
	Word, Balance, DrainRate, ModifiedEpoch string
}

type streamVector struct {
	Word, IncomingRate, SettledUpTo, Available string
}

type accountVector struct {
	checkpointVector
	Owner, Token common.Address
	Slot         common.Hash
	BalanceOf    string
}

type railVector struct {
	streamVector
	Operator, From, Token, Recipient common.Address
	Nonce                            string
	RailID                           common.Hash
}

var vectors struct {
	Block string
	Users []struct {
		Owner common.Address
		Slot  common.Hash
	}
	Accounts    []accountVector
	Permissions []struct {
		Owner, Operator common.Address
		Slot, Word      common.Hash
		Permissions     string
	}
	Rails   []railVector
	Packing struct {
		Checkpoints []checkpointVector
		Streams     []streamVector
	}
}

func TestMain(m *testing.M) {
	raw, err := os.ReadFile("../../../vectors/storage.json")
	if err != nil {
		panic(err)
	}
	if err := json.Unmarshal(raw, &vectors); err != nil {
		panic(err)
	}
	os.Exit(m.Run())
}

func num(hex string) *big.Int { return new(big.Int).SetBytes(common.FromHex(hex)) }

func (r railVector) key() RailKey {
	return RailKey{r.Operator, r.From, r.Token, r.Recipient, num(r.Nonce).Uint64()}
}

var contract = common.HexToAddress("0x00000000000000000000000000000000000000fa")

func TestSlots(t *testing.T) {
	for _, v := range vectors.Users {
		if got := userSlot(v.Owner); got != v.Slot {
			t.Errorf("userSlot(%s) = %s, want %s", v.Owner, got, v.Slot)
		}
	}
	for _, v := range vectors.Accounts {
		if got := AccountSlot(v.Owner, v.Token); got != v.Slot {
			t.Errorf("AccountSlot(%s, %s) = %s, want %s", v.Owner, v.Token, got, v.Slot)
		}
	}
	for _, v := range vectors.Permissions {
		if got := PermissionsSlot(v.Owner, v.Operator); got != v.Slot {
			t.Errorf("PermissionsSlot(%s, %s) = %s, want %s", v.Owner, v.Operator, got, v.Slot)
		}
	}
	for _, v := range vectors.Rails {
		if got := RailID(v.key()); got != v.RailID {
			t.Errorf("RailID(%+v) = %s, want %s", v.key(), got, v.RailID)
		}
	}
}

func TestUnpack(t *testing.T) {
	checkpoints := vectors.Packing.Checkpoints
	for _, v := range vectors.Accounts {
		checkpoints = append(checkpoints, v.checkpointVector)
	}
	for _, v := range checkpoints {
		want := Checkpoint{num(v.Balance), num(v.DrainRate), num(v.ModifiedEpoch).Uint64()}
		if got := UnpackCheckpoint(common.HexToHash(v.Word)); !reflect.DeepEqual(got, want) {
			t.Errorf("UnpackCheckpoint(%s) = %+v, want %+v", v.Word, got, want)
		}
	}
	streams := vectors.Packing.Streams
	for _, v := range vectors.Rails {
		streams = append(streams, v.streamVector)
	}
	for _, v := range streams {
		settled := num(v.SettledUpTo).Uint64()
		want := Rail{num(v.IncomingRate), settled, num(v.Available), settled != 0}
		if got := UnpackRail(common.HexToHash(v.Word)); !reflect.DeepEqual(got, want) {
			t.Errorf("UnpackRail(%s) = %+v, want %+v", v.Word, got, want)
		}
	}
}

func stateAt(t *testing.T, c Checkpoint, epoch int64) AccountState {
	t.Helper()
	s, err := AccountStateAt(c, big.NewInt(epoch))
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func TestAccountStateAt(t *testing.T) {
	block := num(vectors.Block)
	underfunded := 0
	for _, v := range vectors.Accounts {
		c := UnpackCheckpoint(common.HexToHash(v.Word))
		s, err := AccountStateAt(c, block)
		if err != nil {
			t.Fatal(err)
		}
		if s.Balance.Cmp(num(v.BalanceOf)) != 0 {
			t.Errorf("%s %s: balance %s, want balanceOf %s", v.Owner, v.Token, s.Balance, num(v.BalanceOf))
		}
		if num(v.BalanceOf).Sign() == 0 {
			underfunded++
			if c.Balance.Sign() == 0 || c.DrainRate.Sign() == 0 || s.Debt.Sign() == 0 || s.Runway.Sign() != 0 || s.FundedUntil.Cmp(block) >= 0 {
				t.Errorf("underfunded %s %s: checkpoint %+v, state %+v", v.Owner, v.Token, c, s)
			}
		}
	}
	if underfunded != 1 {
		t.Errorf("%d underfunded accounts, want 1", underfunded)
	}

	max := math.MaxBig256
	b := big.NewInt
	for _, tc := range []struct {
		c     Checkpoint
		epoch int64
		want  AccountState
	}{
		{Checkpoint{b(100), b(0), 0}, 5000, AccountState{b(100), b(0), max, max, b(0), b(5000)}},
		{Checkpoint{b(100), b(30), 1000}, 1001, AccountState{b(70), b(30), b(1003), b(2), b(0), b(1001)}},
		{Checkpoint{b(100), b(30), 1000}, 1003, AccountState{b(10), b(30), b(1003), b(0), b(0), b(1003)}},
		{Checkpoint{b(100), b(30), 1000}, 1004, AccountState{b(0), b(30), b(1003), b(0), b(20), b(1004)}},
		{Checkpoint{b(90), b(30), 1000}, 1004, AccountState{b(0), b(30), b(1003), b(0), b(30), b(1004)}},
	} {
		if got := stateAt(t, tc.c, tc.epoch); !reflect.DeepEqual(got, tc.want) {
			t.Errorf("AccountStateAt(%+v, %d) = %+v, want %+v", tc.c, tc.epoch, got, tc.want)
		}
	}

	if _, err := AccountStateAt(Checkpoint{b(100), b(30), 1000}, b(999)); !errors.Is(err, ErrStorage) {
		t.Errorf("epoch before checkpoint: err = %v, want ErrStorage", err)
	}
}

type request struct {
	method string
	slot   common.Hash
	msg    ethereum.CallMsg
	block  *big.Int
}

// fakeClient answers from the vectors' storage and records every request.
type fakeClient struct {
	t        *testing.T
	words    map[common.Hash]common.Hash
	raw      []byte // when set, the answer to every StorageAt and CallContract
	requests []request
}

func newFake(t *testing.T) *fakeClient {
	words := map[common.Hash]common.Hash{}
	for _, v := range vectors.Accounts {
		words[v.Slot] = common.HexToHash(v.Word)
	}
	for _, v := range vectors.Permissions {
		words[v.Slot] = v.Word
	}
	for _, v := range vectors.Rails {
		words[v.RailID] = common.HexToHash(v.Word)
	}
	return &fakeClient{t: t, words: words}
}

func (f *fakeClient) StorageAt(_ context.Context, account common.Address, key common.Hash, block *big.Int) ([]byte, error) {
	f.requests = append(f.requests, request{method: "StorageAt", slot: key, block: block})
	if account != contract {
		f.t.Errorf("StorageAt of %s, want %s", account, contract)
	}
	if f.raw != nil {
		return f.raw, nil
	}
	word := f.words[key]
	return word[:], nil
}

func (f *fakeClient) CallContract(_ context.Context, msg ethereum.CallMsg, block *big.Int) ([]byte, error) {
	f.requests = append(f.requests, request{method: "CallContract", msg: msg, block: block})
	if f.raw != nil {
		return f.raw, nil
	}
	slots := decodeScript(f.t, msg.Data)
	words := make([][32]byte, len(slots))
	for i, slot := range slots {
		words[i] = f.words[slot]
	}
	return packResult(f.t, words), nil
}

func (f *fakeClient) BlockNumber(context.Context) (uint64, error) {
	f.requests = append(f.requests, request{method: "BlockNumber"})
	return num(vectors.Block).Uint64(), nil
}

func (f *fakeClient) methods() []string {
	var methods []string
	for _, r := range f.requests {
		methods = append(methods, r.method)
	}
	return methods
}

// decodeScript checks data is executeScript(script) with only extsload ops and returns their slots.
func decodeScript(t *testing.T, data []byte) []common.Hash {
	t.Helper()
	method := payabi.FilecoinPayV2.Methods["executeScript"]
	if !bytes.Equal(data[:4], method.ID) {
		t.Fatalf("selector %x, want executeScript %x", data[:4], method.ID)
	}
	args, err := method.Inputs.Unpack(data[4:])
	if err != nil {
		t.Fatal(err)
	}
	script := args[0].([]byte)
	if len(script)%33 != 0 {
		t.Fatalf("script length %d is not a multiple of 33", len(script))
	}
	var slots []common.Hash
	for ; len(script) > 0; script = script[33:] {
		if script[0] != 0x1b {
			t.Fatalf("op %#x, want extsload 0x1b", script[0])
		}
		slots = append(slots, common.BytesToHash(script[1:33]))
	}
	return slots
}

func packResult(t *testing.T, words [][32]byte) []byte {
	t.Helper()
	out, err := payabi.FilecoinPayV2.Methods["executeScript"].Outputs.Pack(words)
	if err != nil {
		t.Fatal(err)
	}
	return out
}

func TestSingleReaders(t *testing.T) {
	ctx := context.Background()
	account, rail, grant := vectors.Accounts[1], vectors.Rails[0], vectors.Permissions[0]
	block := big.NewInt(1055)
	f := newFake(t)

	c, err := ReadCheckpoint(ctx, f, contract, account.Owner, account.Token, block)
	if err != nil || !reflect.DeepEqual(c, UnpackCheckpoint(common.HexToHash(account.Word))) {
		t.Errorf("ReadCheckpoint = %+v, %v", c, err)
	}
	p, err := ReadPermissions(ctx, f, contract, grant.Owner, grant.Operator, block)
	if err != nil || p.Cmp(num(grant.Permissions)) != 0 {
		t.Errorf("ReadPermissions = %v, %v", p, err)
	}
	r, err := ReadRail(ctx, f, contract, rail.key(), block)
	if err != nil || !reflect.DeepEqual(r, UnpackRail(common.HexToHash(rail.Word))) {
		t.Errorf("ReadRail = %+v, %v", r, err)
	}
	want := []request{
		{method: "StorageAt", slot: account.Slot, block: block},
		{method: "StorageAt", slot: grant.Slot, block: block},
		{method: "StorageAt", slot: rail.RailID, block: block},
	}
	if !reflect.DeepEqual(f.requests, want) {
		t.Errorf("requests = %+v, want %+v", f.requests, want)
	}

	missing := rail.key()
	missing.Nonce = 99
	if r, err := ReadRail(ctx, f, contract, missing, nil); err != nil || r.Exists {
		t.Errorf("ReadRail of a missing rail = %+v, %v", r, err)
	}
}

func TestSingleReadersPadShortWords(t *testing.T) {
	ctx := context.Background()
	account, grant := vectors.Accounts[1], vectors.Permissions[0]
	for _, tc := range []struct {
		raw  []byte
		want int64
	}{{[]byte{}, 0}, {[]byte{1}, 1}, {[]byte{1, 0}, 256}} {
		f := newFake(t)
		f.raw = tc.raw
		c, err := ReadCheckpoint(ctx, f, contract, account.Owner, account.Token, nil)
		if err != nil || c.Balance.Int64() != tc.want || c.DrainRate.Sign() != 0 || c.ModifiedEpoch != 0 {
			t.Errorf("ReadCheckpoint with %x = %+v, %v", tc.raw, c, err)
		}
		p, err := ReadPermissions(ctx, f, contract, grant.Owner, grant.Operator, nil)
		if err != nil || p.Int64() != tc.want {
			t.Errorf("ReadPermissions with %x = %v, %v", tc.raw, p, err)
		}
	}
}

func TestSingleReadersRejectOversizedWords(t *testing.T) {
	ctx := context.Background()
	account, rail, grant := vectors.Accounts[1], vectors.Rails[0], vectors.Permissions[0]
	f := newFake(t)
	f.raw = make([]byte, 33)
	if _, err := ReadCheckpoint(ctx, f, contract, account.Owner, account.Token, nil); !errors.Is(err, ErrStorage) {
		t.Errorf("ReadCheckpoint err = %v, want ErrStorage", err)
	}
	if _, err := ReadRail(ctx, f, contract, rail.key(), nil); !errors.Is(err, ErrStorage) {
		t.Errorf("ReadRail err = %v, want ErrStorage", err)
	}
	if _, err := ReadPermissions(ctx, f, contract, grant.Owner, grant.Operator, nil); !errors.Is(err, ErrStorage) {
		t.Errorf("ReadPermissions err = %v, want ErrStorage", err)
	}
}

func TestReadAccountStatePinsBlock(t *testing.T) {
	account := vectors.Accounts[1]
	block := num(vectors.Block)
	f := newFake(t)
	s, err := ReadAccountState(context.Background(), f, contract, account.Owner, account.Token, nil)
	if err != nil {
		t.Fatal(err)
	}
	if s.Balance.Cmp(num(account.BalanceOf)) != 0 || s.Epoch.Cmp(block) != 0 {
		t.Errorf("ReadAccountState = %+v", s)
	}
	want := []request{{method: "BlockNumber"}, {method: "StorageAt", slot: account.Slot, block: block}}
	if !reflect.DeepEqual(f.requests, want) {
		t.Errorf("requests = %+v, want %+v", f.requests, want)
	}
}

func TestGivenBlockIsNotFetched(t *testing.T) {
	ctx := context.Background()
	account := vectors.Accounts[1]
	block := big.NewInt(1055)
	f := newFake(t)
	s, err := ReadAccountState(ctx, f, contract, account.Owner, account.Token, block)
	if err != nil || s.Epoch.Cmp(block) != 0 {
		t.Errorf("ReadAccountState = %+v, %v", s, err)
	}
	states, err := ReadAccountStates(ctx, f, contract, account.Owner, []common.Address{account.Token}, block)
	if err != nil || states[0].Epoch.Cmp(block) != 0 {
		t.Errorf("ReadAccountStates = %+v, %v", states, err)
	}
	if got := f.methods(); !reflect.DeepEqual(got, []string{"StorageAt", "CallContract"}) {
		t.Errorf("methods = %v", got)
	}
}

func TestReadSlots(t *testing.T) {
	rail, account, grant := vectors.Rails[0], vectors.Accounts[1], vectors.Permissions[0]
	slots := []common.Hash{rail.RailID, account.Slot, grant.Slot}
	block := big.NewInt(1055)
	f := newFake(t)
	words, err := ReadSlots(context.Background(), f, contract, slots, block)
	if err != nil {
		t.Fatal(err)
	}
	want := []common.Hash{common.HexToHash(rail.Word), common.HexToHash(account.Word), grant.Word}
	if !reflect.DeepEqual(words, want) {
		t.Errorf("words = %v, want %v", words, want)
	}
	if len(f.requests) != 1 || f.requests[0].method != "CallContract" {
		t.Fatalf("requests = %+v, want one CallContract", f.requests)
	}
	r := f.requests[0]
	if r.msg.To == nil || *r.msg.To != contract || r.msg.From != (common.Address{}) || r.block != block {
		t.Errorf("call = %+v at %v", r.msg, r.block)
	}
	if got := decodeScript(t, r.msg.Data); !reflect.DeepEqual(got, slots) {
		t.Errorf("script slots = %v, want %v", got, slots)
	}
}

func TestReadSlotsPinsBlock(t *testing.T) {
	f := newFake(t)
	if _, err := ReadSlots(context.Background(), f, contract, []common.Hash{vectors.Rails[0].RailID}, nil); err != nil {
		t.Fatal(err)
	}
	if got := f.methods(); !reflect.DeepEqual(got, []string{"BlockNumber", "CallContract"}) {
		t.Errorf("methods = %v", got)
	}
	if f.requests[1].block.Cmp(num(vectors.Block)) != 0 {
		t.Errorf("call at %v, want %v", f.requests[1].block, num(vectors.Block))
	}
}

func TestReadSlotsRejectsBadResults(t *testing.T) {
	slots := []common.Hash{vectors.Rails[0].RailID, vectors.Accounts[0].Slot}
	for name, raw := range map[string][]byte{
		"one word too few":  packResult(t, make([][32]byte, 1)),
		"one word too many": packResult(t, make([][32]byte, 3)),
		"malformed":         {1, 2, 3},
	} {
		f := newFake(t)
		f.raw = raw
		if _, err := ReadSlots(context.Background(), f, contract, slots, big.NewInt(1)); !errors.Is(err, ErrStorage) {
			t.Errorf("%s: err = %v, want ErrStorage", name, err)
		}
	}
}

func TestReadAccountStates(t *testing.T) {
	alice := vectors.Accounts[0].Owner
	tokens := []common.Address{vectors.Accounts[1].Token, vectors.Accounts[0].Token}
	f := newFake(t)
	states, err := ReadAccountStates(context.Background(), f, contract, alice, tokens, nil)
	if err != nil {
		t.Fatal(err)
	}
	for i, v := range []accountVector{vectors.Accounts[1], vectors.Accounts[0]} {
		if states[i].Balance.Cmp(num(v.BalanceOf)) != 0 || states[i].Epoch.Cmp(num(vectors.Block)) != 0 {
			t.Errorf("states[%d] = %+v, want balance %s", i, states[i], num(v.BalanceOf))
		}
	}
	if got := f.methods(); !reflect.DeepEqual(got, []string{"BlockNumber", "CallContract"}) {
		t.Errorf("methods = %v", got)
	}
}

func TestEmptyListsMakeNoRequest(t *testing.T) {
	ctx := context.Background()
	f := newFake(t)
	if words, err := ReadSlots(ctx, f, contract, nil, nil); err != nil || len(words) != 0 {
		t.Errorf("ReadSlots = %v, %v", words, err)
	}
	if states, err := ReadAccountStates(ctx, f, contract, vectors.Accounts[0].Owner, nil, nil); err != nil || len(states) != 0 {
		t.Errorf("ReadAccountStates = %v, %v", states, err)
	}
	if len(f.requests) != 0 {
		t.Errorf("requests = %+v", f.requests)
	}
}
