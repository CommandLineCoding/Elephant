package models

import "testing"

func TestEnvelopeType(t *testing.T) {
	cases := []struct {
		name, content string
		typ           int
		ok            bool
	}{
		{"plaintext", `{"type":0,"ciphertext":"hi"}`, 0, true},
		{"a direct message", `{"type":3,"ciphertext":"x"}`, 3, true},
		{"a sender-key message", `{"type":4,"ciphertext":"x"}`, 4, true},
		{"no type", `{"ciphertext":"x"}`, 0, false},
		{"not JSON", `hello`, 0, false},
		{"empty", ``, 0, false},
		{"a type that is not a number", `{"type":"4","ciphertext":"x"}`, 0, false},
	}
	for _, c := range cases {
		typ, ok := EnvelopeType(c.content)
		if typ != c.typ || ok != c.ok {
			t.Errorf("%s: (%d, %v), want (%d, %v)", c.name, typ, ok, c.typ, c.ok)
		}
	}
}

func TestOnlyTypeFourIsAnEncryptedGroupMessage(t *testing.T) {
	for content, want := range map[string]bool{
		`{"type":4,"ciphertext":"x"}`: true,
		`{"type":0,"ciphertext":"x"}`: false,
		`{"type":3,"ciphertext":"x"}`: false,
		`plain text`:                  false,
		``:                            false,
	} {
		if got := IsSenderKeyEnvelope(content); got != want {
			t.Errorf("%q: %v, want %v", content, got, want)
		}
	}
}
