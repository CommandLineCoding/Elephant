package routes

import (
	"net/http"
	"strings"
	"testing"
)

func TestDecliningAndMissedCallsNeedASignedInUser(t *testing.T) {
	if c, _ := callJSON(t, "POST", "/api/calls/c1/decline", "", nil); c != http.StatusUnauthorized {
		t.Errorf("decline without a token: %d", c)
	}
	if c, _ := callJSON(t, "GET", "/api/calls/missed", "", nil); c != http.StatusUnauthorized {
		t.Errorf("missed calls without a token: %d", c)
	}
}

func TestDecliningACallThatIsGoneIsNotAnError(t *testing.T) {
	tok := tokenFor(t, sessionUser(t))
	code, resp := callJSON(t, "POST", "/api/calls/no-such-call/decline", tok, nil)
	if code != http.StatusOK || !resp.Success {
		t.Fatalf("decline: %d %+v", code, resp)
	}
	var data struct {
		Declined bool `json:"declined"`
	}
	decode(t, resp.Data, &data)
	if data.Declined {
		t.Error("an unknown call was reported as declined")
	}
}

func TestACallIDThatIsTooLongIsRefused(t *testing.T) {
	tok := tokenFor(t, sessionUser(t))
	long := strings.Repeat("a", 65)
	if code, _ := callJSON(t, "POST", "/api/calls/"+long+"/decline", tok, nil); code != http.StatusBadRequest {
		t.Errorf("a 65-character call ID: %d", code)
	}
}

func TestNoMissedCallsIsAnEmptyList(t *testing.T) {
	tok := tokenFor(t, sessionUser(t))
	code, resp := callJSON(t, "GET", "/api/calls/missed", tok, nil)
	var list []map[string]string
	decode(t, resp.Data, &list)
	if code != http.StatusOK || list == nil || len(list) != 0 {
		t.Errorf("missed calls: %d %v", code, list)
	}
}

func TestPendingCallNeedsASignedInUser(t *testing.T) {
	if c, _ := callJSON(t, "GET", "/api/calls/pending", "", nil); c != http.StatusUnauthorized {
		t.Errorf("pending call without a token: %d", c)
	}
}

func TestNothingRingingIsASuccessWithNoData(t *testing.T) {
	tok := tokenFor(t, sessionUser(t))
	code, resp := callJSON(t, "GET", "/api/calls/pending", tok, nil)
	if code != http.StatusOK || !resp.Success {
		t.Fatalf("pending: %d %+v", code, resp)
	}
	if resp.Data != nil {
		t.Errorf("nothing is ringing, but data was %v", resp.Data)
	}
}
