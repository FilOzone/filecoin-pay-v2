package payabi

import "testing"

func TestMethods(t *testing.T) {
	for _, name := range []string{"executeScript", "extsload"} {
		if _, ok := FilecoinPayV2.Methods[name]; !ok {
			t.Errorf("no method %s", name)
		}
	}
}
