package env

import "strings"

// MultiDevice reports whether MULTI_DEVICE is on.
func MultiDevice() bool {
	return strings.EqualFold(strings.TrimSpace(MULTI_DEVICE), "true")
}
