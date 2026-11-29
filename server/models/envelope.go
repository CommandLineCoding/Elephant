package models

import "encoding/json"

// EnvelopeSenderKey is the envelope type of an end-to-end encrypted group
// message (libsignal's SenderKeyMessage). Type 0 is plaintext. See
// docs/GROUP_E2EE.md.
const EnvelopeSenderKey = 4

// EnvelopeType reads the type from a message's content, which is the envelope
// {"type": <int>, "ciphertext": "..."}. ok is false if it isn't one.
func EnvelopeType(content string) (typ int, ok bool) {
	var env struct {
		Type       *int   `json:"type"`
		Ciphertext string `json:"ciphertext"`
	}
	if err := json.Unmarshal([]byte(content), &env); err != nil || env.Type == nil {
		return 0, false
	}
	return *env.Type, true
}

// IsSenderKeyEnvelope reports whether content is an encrypted group message.
func IsSenderKeyEnvelope(content string) bool {
	typ, ok := EnvelopeType(content)
	return ok && typ == EnvelopeSenderKey
}
