package services

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"

	"github.com/commandlinecoding/elephant/server/models"
)

// devicesOf is a device lister over a fixed list.
func devicesOf(by map[string][]int) deviceLister {
	return func(_ context.Context, id string) ([]int, error) { return by[id], nil }
}

func copyFor(user string, device int) models.MessageCopy {
	return models.MessageCopy{UserID: user, Device: device, Content: "ct-" + user + "-" + string(rune('0'+device))}
}

func directMsg(copies ...models.MessageCopy) models.WSMessage {
	return models.WSMessage{Type: "chat", ReceiverID: "bob", MessageID: "m1", Copies: copies}
}

// code is the error_code of a refusal, or "" if there is none.
func code(r *sendRefusal) string {
	if r == nil {
		return ""
	}
	var m map[string]interface{}
	_ = json.Unmarshal(r.frame, &m)
	s, _ := m["error_code"].(string)
	return s
}

func listsIn(t *testing.T, r *sendRefusal) map[string][]int {
	t.Helper()
	var m struct {
		Devices map[string][]int `json:"devices"`
	}
	if err := json.Unmarshal(r.frame, &m); err != nil {
		t.Fatal(err)
	}
	return m.Devices
}

func TestAMessageBetweenSingleDeviceAccountsNeedsNoCopies(t *testing.T) {
	list := devicesOf(map[string][]int{"alice": {1}, "bob": {1}})

	plan, refusal := planDirectCopies(context.Background(), list, "alice", 1, directMsg())

	if plan != nil || refusal != nil {
		t.Errorf("plan %+v, refusal %s", plan, code(refusal))
	}
}

func TestAnOlderAppCannotMessageAnAccountWithSeveralDevices(t *testing.T) {
	for name, list := range map[string]deviceLister{
		"the receiver has two devices": devicesOf(map[string][]int{"alice": {1}, "bob": {1, 2}}),
		"the sender has another one":   devicesOf(map[string][]int{"alice": {1, 2}, "bob": {1}}),
	} {
		plan, refusal := planDirectCopies(context.Background(), list, "alice", 1, directMsg())
		if plan != nil || code(refusal) != "update_required" {
			t.Errorf("%s: plan %+v, refusal %q", name, plan, code(refusal))
		}
	}
}

func TestCopiesForEveryDeviceAreAccepted(t *testing.T) {
	list := devicesOf(map[string][]int{"alice": {1, 2}, "bob": {1, 2, 3}})
	msg := directMsg(copyFor("bob", 3), copyFor("bob", 1), copyFor("alice", 2), copyFor("bob", 2))

	plan, refusal := planDirectCopies(context.Background(), list, "alice", 1, msg)

	if refusal != nil {
		t.Fatalf("refused: %s", refusal.frame)
	}
	if plan.ContentDevice != 1 || plan.Content != copyFor("bob", 1).Content {
		t.Errorf("content is device %d's: %q", plan.ContentDevice, plan.Content)
	}
	if len(plan.Receiver) != 3 || len(plan.Sync) != 1 || plan.Sync[0].UserID != "alice" || plan.Sync[0].Device != 2 {
		t.Errorf("receiver %+v, sync %+v", plan.Receiver, plan.Sync)
	}
	// What goes in message_copies: every copy but the one kept as the content.
	others := plan.Others()
	if len(others) != 3 {
		t.Fatalf("others = %+v", others)
	}
	for _, o := range others {
		if o.UserID == "bob" && o.Device == plan.ContentDevice {
			t.Errorf("the content's own copy was stored again: %+v", o)
		}
	}
}

func TestTheContentIsTheLowestDevicesCopyWhateverItsNumber(t *testing.T) {
	list := devicesOf(map[string][]int{"alice": {1}, "bob": {2, 3}})
	msg := directMsg(copyFor("bob", 3), copyFor("bob", 2))

	plan, refusal := planDirectCopies(context.Background(), list, "alice", 1, msg)

	if refusal != nil || plan.ContentDevice != 2 {
		t.Errorf("content device %v, refusal %v", plan, code(refusal))
	}
}

func TestCopiesThatDontMatchTheDevicesAreSentBackWithTheCurrentLists(t *testing.T) {
	list := devicesOf(map[string][]int{"alice": {1, 3}, "bob": {1, 2}})
	cases := map[string][]models.MessageCopy{
		"a receiver device is missing":         {copyFor("bob", 1), copyFor("alice", 3)},
		"a sync copy is missing":               {copyFor("bob", 1), copyFor("bob", 2)},
		"a device that doesn't exist":          {copyFor("bob", 1), copyFor("bob", 2), copyFor("bob", 9), copyFor("alice", 3)},
		"one device swapped for a made-up one": {copyFor("bob", 1), copyFor("bob", 9), copyFor("alice", 3)},
		"a copy for the sending device":        {copyFor("bob", 1), copyFor("bob", 2), copyFor("alice", 3), copyFor("alice", 1)},
		"a copy for someone else's device":     {copyFor("bob", 1), copyFor("bob", 2), copyFor("alice", 3), copyFor("carol", 1)},
		"only the receiver's first device":     {copyFor("bob", 1)},
	}
	for name, copies := range cases {
		plan, refusal := planDirectCopies(context.Background(), list, "alice", 1, directMsg(copies...))
		if plan != nil || code(refusal) != "devices_changed" {
			t.Errorf("%s: plan %+v, refusal %q", name, plan, code(refusal))
			continue
		}
		got := listsIn(t, refusal)
		if len(got["bob"]) != 2 || got["bob"][0] != 1 || got["bob"][1] != 2 || len(got["alice"]) != 2 || got["alice"][0] != 1 || got["alice"][1] != 3 {
			t.Errorf("%s: the current lists were %v, want bob [1 2] and alice [1 3]", name, got)
		}
	}
}

func TestMalformedCopiesAreRefusedWithoutTheLists(t *testing.T) {
	list := devicesOf(map[string][]int{"alice": {1}, "bob": {1}})
	many := make([]models.MessageCopy, maxCopies+1)
	for i := range many {
		many[i] = copyFor("bob", i+1)
	}
	noID := directMsg(copyFor("bob", 1))
	noID.MessageID = ""
	for name, msg := range map[string]models.WSMessage{
		"a copy with no content": directMsg(models.MessageCopy{UserID: "bob", Device: 1, Content: "  "}),
		"the same copy twice":    directMsg(copyFor("bob", 1), copyFor("bob", 1)),
		"too many copies":        directMsg(many...),
		"no message id":          noID,
	} {
		plan, refusal := planDirectCopies(context.Background(), list, "alice", 1, msg)
		if plan != nil || code(refusal) != "send_failed" {
			t.Errorf("%s: plan %+v, refusal %q", name, plan, code(refusal))
		}
	}
}

func TestACopyForADeviceIsMatchedCaseInsensitivelyByUser(t *testing.T) {
	list := devicesOf(map[string][]int{"alice": {1}, "bob-id": {1}})
	msg := models.WSMessage{Type: "chat", ReceiverID: "bob-id", MessageID: "m1",
		Copies: []models.MessageCopy{{UserID: strings.ToUpper("bob-id"), Device: 1, Content: "x"}}}

	if plan, refusal := planDirectCopies(context.Background(), list, "alice", 1, msg); refusal != nil || plan == nil {
		t.Errorf("an upper-case user id was refused: %v", code(refusal))
	}
}

func TestANoteToYourselfGoesToYourOtherDevices(t *testing.T) {
	list := devicesOf(map[string][]int{"alice": {1, 2, 3}})
	msg := models.WSMessage{Type: "chat", ReceiverID: "alice", MessageID: "m1",
		Copies: []models.MessageCopy{copyFor("alice", 2), copyFor("alice", 3)}}

	plan, refusal := planDirectCopies(context.Background(), list, "alice", 1, msg)

	if refusal != nil || plan.ContentDevice != 2 || len(plan.Receiver) != 2 || len(plan.Sync) != 0 {
		t.Errorf("plan %+v, refusal %q", plan, code(refusal))
	}
}

func TestAReceiverWithNoKeysCantBeSentCopies(t *testing.T) {
	list := devicesOf(map[string][]int{"alice": {1}})
	if plan, refusal := planDirectCopies(context.Background(), list, "alice", 1, directMsg(copyFor("bob", 1))); plan != nil || refusal == nil {
		t.Errorf("a message to someone with no device was accepted: %+v", plan)
	}
}

func TestAFailureToLoadTheDevicesRefusesTheMessage(t *testing.T) {
	broken := func(context.Context, string) ([]int, error) { return nil, errors.New("database down") }
	plan, refusal := planDirectCopies(context.Background(), broken, "alice", 1, directMsg())
	if plan != nil || code(refusal) != "send_failed" {
		t.Errorf("plan %+v, refusal %q", plan, code(refusal))
	}
}

func TestMultiDeviceInvolvedLooksAtBothAccounts(t *testing.T) {
	list := devicesOf(map[string][]int{"a": {1}, "b": {1}, "c": {1, 2}})
	for _, tc := range []struct {
		x, y string
		want bool
	}{{"a", "b", false}, {"a", "c", true}, {"c", "a", true}, {"a", "nobody", false}} {
		got, err := multiDeviceInvolved(context.Background(), list, tc.x, tc.y)
		if err != nil || got != tc.want {
			t.Errorf("%s,%s = %v, %v", tc.x, tc.y, got, err)
		}
	}
	if _, err := multiDeviceInvolved(context.Background(), func(context.Context, string) ([]int, error) { return nil, errors.New("x") }, "a", "b"); err == nil {
		t.Error("a failure to load was hidden")
	}
}
