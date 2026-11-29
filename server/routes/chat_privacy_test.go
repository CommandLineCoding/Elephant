package routes

import (
	"net/http"
	"testing"
)

func TestChatPrivacyNeedsASignedInUser(t *testing.T) {
	for _, c := range [][2]string{
		{"GET", "/api/users/me/chat-privacy"},
		{"PUT", "/api/users/me/chat-privacy/00000000-0000-0000-0000-000000000001"},
		{"DELETE", "/api/users/me/chat-privacy/00000000-0000-0000-0000-000000000001"},
	} {
		if code, _ := callJSON(t, c[0], c[1], "", map[string]interface{}{"typing": false}); code != http.StatusUnauthorized {
			t.Errorf("%s %s without a token: %d", c[0], c[1], code)
		}
	}
}

func TestChatPrivacyCanBeSetListedAndCleared(t *testing.T) {
	me, peer := sessionUser(t), sessionUser(t)
	tok := tokenFor(t, me)
	path := "/api/users/me/chat-privacy/" + peer

	code, resp := callJSON(t, "PUT", path, tok, map[string]interface{}{"online_status": "nobody", "typing": false})
	if code != http.StatusOK {
		t.Fatalf("set: %d %s", code, resp.Error)
	}
	code, resp = callJSON(t, "GET", "/api/users/me/chat-privacy", tok, nil)
	var list []struct {
		UserID       string  `json:"user_id"`
		OnlineStatus *string `json:"online_status"`
		ReadReceipts *bool   `json:"read_receipts"`
		Typing       *bool   `json:"typing"`
	}
	decode(t, resp.Data, &list)
	if code != http.StatusOK || len(list) != 1 || list[0].UserID != peer ||
		list[0].OnlineStatus == nil || *list[0].OnlineStatus != "nobody" ||
		list[0].ReadReceipts != nil || list[0].Typing == nil || *list[0].Typing {
		t.Errorf("list: %d %+v", code, list)
	}

	if code, _ := callJSON(t, "DELETE", path, tok, nil); code != http.StatusOK {
		t.Fatalf("delete: %d", code)
	}
	_, resp = callJSON(t, "GET", "/api/users/me/chat-privacy", tok, nil)
	var empty []struct {
		UserID string `json:"user_id"`
	}
	decode(t, resp.Data, &empty)
	if len(empty) != 0 {
		t.Errorf("after delete: %+v", empty)
	}
}

func TestSettingNothingRemovesTheOverride(t *testing.T) {
	me, peer := sessionUser(t), sessionUser(t)
	tok := tokenFor(t, me)
	path := "/api/users/me/chat-privacy/" + peer
	callJSON(t, "PUT", path, tok, map[string]interface{}{"read_receipts": false})
	if code, _ := callJSON(t, "PUT", path, tok, map[string]interface{}{}); code != http.StatusOK {
		t.Fatalf("empty set: %d", code)
	}
	_, resp := callJSON(t, "GET", "/api/users/me/chat-privacy", tok, nil)
	var list []struct {
		UserID string `json:"user_id"`
	}
	decode(t, resp.Data, &list)
	if len(list) != 0 {
		t.Errorf("an empty set kept the override: %+v", list)
	}
}

func TestChatPrivacyRefusesBadInput(t *testing.T) {
	me, peer := sessionUser(t), sessionUser(t)
	tok := tokenFor(t, me)
	cases := []struct {
		name, path string
		body       map[string]interface{}
		want       int
	}{
		{"not an id", "/api/users/me/chat-privacy/nope", map[string]interface{}{"typing": false}, http.StatusBadRequest},
		{"yourself", "/api/users/me/chat-privacy/" + me, map[string]interface{}{"typing": false}, http.StatusBadRequest},
		{"unknown audience", "/api/users/me/chat-privacy/" + peer, map[string]interface{}{"online_status": "friends"}, http.StatusBadRequest},
	}
	for _, c := range cases {
		if code, _ := callJSON(t, "PUT", c.path, tok, c.body); code != c.want {
			t.Errorf("%s: %d, want %d", c.name, code, c.want)
		}
	}
	if code, _ := callJSON(t, "DELETE", "/api/users/me/chat-privacy/nope", tok, nil); code != http.StatusBadRequest {
		t.Errorf("delete with a bad id: %d", code)
	}
}
