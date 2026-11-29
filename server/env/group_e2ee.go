package env

import "strings"

// GroupE2EERequired reports whether GROUP_E2EE_REQUIRED is on.
func GroupE2EERequired() bool {
	return strings.EqualFold(strings.TrimSpace(GROUP_E2EE_REQUIRED), "true")
}
