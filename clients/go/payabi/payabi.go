// Package payabi is the ABI of the FilecoinPayV2 contract.
package payabi

import (
	"bytes"
	_ "embed"

	"github.com/ethereum/go-ethereum/accounts/abi"
)

// JSON is the contract ABI as `forge inspect FilecoinPayV2 abi --json` prints it.
//
//go:embed FilecoinPayV2.abi.json
var JSON []byte

// FilecoinPayV2 is JSON parsed.
var FilecoinPayV2 = mustParse()

func mustParse() abi.ABI {
	parsed, err := abi.JSON(bytes.NewReader(JSON))
	if err != nil {
		panic("payabi: " + err.Error())
	}
	return parsed
}
