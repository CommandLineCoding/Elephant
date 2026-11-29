package routes

import (
	"net/http"
	"testing"
	"time"

	"github.com/commandlinecoding/elephant/server/config"
	"github.com/commandlinecoding/elephant/server/env"
	"github.com/commandlinecoding/elephant/server/models"
)

// requireGroupE2EE turns GROUP_E2EE_REQUIRED on or off for a test.
func requireGroupE2EE(t *testing.T, on bool) {
	t.Helper()
	old := env.GROUP_E2EE_REQUIRED
	env.GROUP_E2EE_REQUIRED = "false"
	if on {
		env.GROUP_E2EE_REQUIRED = "true"
	}
	t.Cleanup(func() { env.GROUP_E2EE_REQUIRED = old })
}

// uploadKeys gives a session's user a device, as the app does at first start.
func uploadKeys(t *testing.T, token, device string) {
	t.Helper()
	code, resp := callJSON(t, "POST", "/api/e2ee/keys", token, map[string]interface{}{
		"device_id": device, "identity_key": "ik-" + device, "signed_prekey": "spk", "signature": "sig",
	})
	if code != http.StatusOK {
		t.Fatalf("upload keys: %d %s", code, resp.Error)
	}
}

// supportsGroupE2EE makes a session's user a person whose app supports it.
func supportsGroupE2EE(t *testing.T, token string) {
	t.Helper()
	uploadKeys(t, token, "main")
	if code, resp := callJSON(t, "PUT", "/api/e2ee/features", token, map[string]interface{}{
		"device_id": "main", "features": []string{"group_e2ee"},
	}); code != http.StatusOK {
		t.Fatalf("set features: %d %s", code, resp.Error)
	}
}

type memberRow struct {
	UserID    string `json:"user_id"`
	GroupE2EE bool   `json:"group_e2ee"`
}

func membersOf(t *testing.T, token, groupID string) map[string]bool {
	t.Helper()
	code, resp := callJSON(t, "GET", "/api/groups/"+groupID+"/members", token, nil)
	if code != http.StatusOK {
		t.Fatalf("members: %d", code)
	}
	var rows []memberRow
	decode(t, resp.Data, &rows)
	out := map[string]bool{}
	for _, r := range rows {
		out[r.UserID] = r.GroupE2EE
	}
	return out
}

func TestADeviceSaysWhatItSupports(t *testing.T) {
	tok := tokenFor(t, sessionUser(t))
	if c, _ := callJSON(t, "PUT", "/api/e2ee/features", "", map[string]interface{}{"features": []string{}}); c != http.StatusUnauthorized {
		t.Errorf("without a token: %d", c)
	}
	if c, _ := callJSON(t, "PUT", "/api/e2ee/features", tok, map[string]interface{}{"features": []string{"group_e2ee"}}); c != http.StatusNotFound {
		t.Errorf("before the device uploaded keys: %d", c)
	}
	uploadKeys(t, tok, "main")
	code, resp := callJSON(t, "PUT", "/api/e2ee/features", tok, map[string]interface{}{
		"features": []string{"group_e2ee", "group_e2ee", "make_coffee"},
	})
	var kept []string
	decode(t, resp.Data, &kept)
	if code != http.StatusOK || len(kept) != 1 || kept[0] != "group_e2ee" {
		t.Errorf("unknown and repeated features should be dropped: %d %v", code, kept)
	}
}

func TestTheMemberListSaysWhoCanTakePartInEncryptedGroups(t *testing.T) {
	g, admin, member, _ := aGroup(t)
	if got := membersOf(t, admin, g.ID); len(got) != 2 {
		t.Fatalf("members: %v", got)
	} else {
		for id, ok := range got {
			if ok {
				t.Errorf("%s is shown as supporting it before saying so", id)
			}
		}
	}

	supportsGroupE2EE(t, member)
	supporting := 0
	for _, ok := range membersOf(t, admin, g.ID) {
		if ok {
			supporting++
		}
	}
	if supporting != 1 {
		t.Errorf("%d members shown as supporting it, want 1", supporting)
	}

	// With a second device that doesn't support it, they don't count.
	uploadKeys(t, member, "tablet")
	supporting = 0
	for _, ok := range membersOf(t, admin, g.ID) {
		if ok {
			supporting++
		}
	}
	if supporting != 0 {
		t.Errorf("a member with an unsupporting second device is shown as supporting it")
	}
}

func TestAddingSomeoneWhoCantTakePartIsRefusedOnlyWhenRequired(t *testing.T) {
	g, admin, _, _ := aGroup(t)
	newcomer, newcomerTok := sessionUser(t), ""
	newcomerTok = tokenFor(t, newcomer)
	add := func() (int, models.JSONResponse) {
		return callJSON(t, "POST", "/api/groups/"+g.ID+"/members", admin, map[string]interface{}{"user_id": newcomer})
	}

	requireGroupE2EE(t, true)
	code, resp := add()
	if code != http.StatusConflict || resp.ErrorCode != "update_required" {
		t.Fatalf("an app that can't take part was added: %d %+v", code, resp)
	}
	if isMember(t, g.ID, newcomer) {
		t.Error("the person was added despite the refusal")
	}

	supportsGroupE2EE(t, newcomerTok)
	if code, resp := add(); code != http.StatusOK {
		t.Fatalf("someone whose app supports it was refused: %d %s", code, resp.Error)
	}
	if !isMember(t, g.ID, newcomer) {
		t.Error("the person was not added")
	}
}

func TestAMemberWithOneUnsupportingDeviceIsRefusedWhenRequired(t *testing.T) {
	g, admin, _, _ := aGroup(t)
	newcomer := sessionUser(t)
	tok := tokenFor(t, newcomer)
	supportsGroupE2EE(t, tok)
	uploadKeys(t, tok, "tablet") // a second device that hasn't said it supports it

	requireGroupE2EE(t, true)
	code, resp := callJSON(t, "POST", "/api/groups/"+g.ID+"/members", admin, map[string]interface{}{"user_id": newcomer})
	if code != http.StatusConflict || resp.ErrorCode != "update_required" {
		t.Errorf("added someone with a device that can't take part: %d %+v", code, resp)
	}
}

func TestAddingIsUnchangedWhenNotRequired(t *testing.T) {
	g, admin, _, _ := aGroup(t)
	newcomer := sessionUser(t)
	requireGroupE2EE(t, false)
	if code, resp := callJSON(t, "POST", "/api/groups/"+g.ID+"/members", admin, map[string]interface{}{"user_id": newcomer}); code != http.StatusOK {
		t.Fatalf("add: %d %s", code, resp.Error)
	}
}

func TestJoiningByInviteNeedsAnAppThatCanTakePartWhenRequired(t *testing.T) {
	g, _, _, newcomerTok, newcomer, code := anInvite(t)
	requireGroupE2EE(t, true)

	c, resp := callJSON(t, "POST", "/api/invites/"+code+"/join", newcomerTok, nil)
	if c != http.StatusConflict || resp.ErrorCode != "update_required" {
		t.Fatalf("join with an app that can't take part: %d %+v", c, resp)
	}
	if isMember(t, g.ID, newcomer) {
		t.Error("joined despite the refusal")
	}

	supportsGroupE2EE(t, newcomerTok)
	if c, resp := callJSON(t, "POST", "/api/invites/"+code+"/join", newcomerTok, nil); c != http.StatusOK {
		t.Fatalf("join with an app that can: %d %s", c, resp.Error)
	}
	if !isMember(t, g.ID, newcomer) {
		t.Error("did not join")
	}
}

func TestApprovingARequestNeedsAnAppThatCanTakePartWhenRequired(t *testing.T) {
	g, admin, _, newcomerTok, newcomer, code := anInvite(t)
	if c, _ := callJSON(t, "PUT", "/api/groups/"+g.ID+"/invite", admin, map[string]interface{}{"require_approval": true}); c != http.StatusOK {
		t.Fatalf("require approval: %d", c)
	}
	// The request is made while encryption isn't required yet...
	requireGroupE2EE(t, false)
	if c, _ := callJSON(t, "POST", "/api/invites/"+code+"/join", newcomerTok, nil); c != http.StatusOK {
		t.Fatalf("ask to join: %d", c)
	}
	// ...and approved after it is, which an app that can't take part can't get.
	requireGroupE2EE(t, true)
	if c, resp := callJSON(t, "POST", "/api/groups/"+g.ID+"/requests/"+newcomer, admin, nil); c != http.StatusConflict || resp.ErrorCode != "update_required" {
		t.Fatalf("approved an app that can't take part: %d %+v", c, resp)
	}
	if isMember(t, g.ID, newcomer) {
		t.Error("became a member despite the refusal")
	}
	supportsGroupE2EE(t, newcomerTok)
	if c, resp := callJSON(t, "POST", "/api/groups/"+g.ID+"/requests/"+newcomer, admin, nil); c != http.StatusOK {
		t.Fatalf("approve: %d %s", c, resp.Error)
	}
	if !isMember(t, g.ID, newcomer) {
		t.Error("not a member after approval")
	}
}

func TestANewMemberSeesHistoryFromWhenTheyJoinedWhenRequired(t *testing.T) {
	g, admin, member, _ := aGroup(t)
	var adminID string
	if err := config.DB.QueryRow(t.Context(), `SELECT created_by::text FROM groups WHERE id = $1::uuid`, g.ID).Scan(&adminID); err != nil {
		t.Fatal(err)
	}
	// Before the member joined, and after.
	if _, err := config.DB.Exec(t.Context(), `UPDATE group_members SET joined_at = $2 WHERE group_id = $1::uuid AND role = 'member'`, g.ID, time.Now().Add(-time.Hour)); err != nil {
		t.Fatal(err)
	}
	mustExec(t, `INSERT INTO messages (sender_id, group_id, content, created_at) VALUES ($1::uuid, $2::uuid, 'before', NOW() - interval '3 hours')`, adminID, g.ID)
	mustExec(t, `INSERT INTO messages (sender_id, group_id, content, created_at) VALUES ($1::uuid, $2::uuid, 'after', NOW() - interval '10 minutes')`, adminID, g.ID)

	contents := func() map[string]bool {
		_, resp := callJSON(t, "GET", "/api/groups/"+g.ID+"/messages", member, nil)
		var msgs []struct {
			Content string `json:"content"`
		}
		decode(t, resp.Data, &msgs)
		out := map[string]bool{}
		for _, m := range msgs {
			out[m.Content] = true
		}
		return out
	}
	_ = admin

	requireGroupE2EE(t, false)
	if got := contents(); !got["before"] || !got["after"] {
		t.Errorf("history changed though encryption isn't required: %v", got)
	}
	requireGroupE2EE(t, true)
	if got := contents(); got["before"] || !got["after"] {
		t.Errorf("history should start from when they joined: %v", got)
	}
}

func TestEditingAGroupMessageNeedsEncryptionWhenRequired(t *testing.T) {
	g, admin, _, _ := aGroup(t)
	var adminID, msgID string
	if err := config.DB.QueryRow(t.Context(), `SELECT created_by::text FROM groups WHERE id = $1::uuid`, g.ID).Scan(&adminID); err != nil {
		t.Fatal(err)
	}
	if err := config.DB.QueryRow(t.Context(),
		`INSERT INTO messages (sender_id, group_id, content) VALUES ($1::uuid, $2::uuid, '{"type":4,"ciphertext":"a"}') RETURNING id::text`,
		adminID, g.ID).Scan(&msgID); err != nil {
		t.Fatal(err)
	}
	edit := func(content string) (int, models.JSONResponse) {
		return callJSON(t, "PUT", "/api/messages/"+msgID, admin, map[string]interface{}{"content": content})
	}
	plain := `{"type":0,"ciphertext":"edited"}`
	sealed := `{"type":4,"ciphertext":"edited"}`

	requireGroupE2EE(t, false)
	if code, resp := edit(plain); code != http.StatusOK {
		t.Fatalf("a plaintext edit was refused though encryption isn't required: %d %s", code, resp.Error)
	}

	requireGroupE2EE(t, true)
	code, resp := edit(plain)
	if code != http.StatusConflict || resp.ErrorCode != "update_required" {
		t.Errorf("a plaintext edit of a group message was accepted: %d %+v", code, resp)
	}
	if code, resp := edit(sealed); code != http.StatusOK {
		t.Errorf("an encrypted edit was refused: %d %s", code, resp.Error)
	}
}

func TestEditingADirectMessageIsUnaffected(t *testing.T) {
	sender, receiver := sessionUser(t), sessionUser(t)
	tok := tokenFor(t, sender)
	var msgID string
	if err := config.DB.QueryRow(t.Context(),
		`INSERT INTO messages (sender_id, receiver_id, content) VALUES ($1::uuid, $2::uuid, '{"type":3,"ciphertext":"a"}') RETURNING id::text`,
		sender, receiver).Scan(&msgID); err != nil {
		t.Fatal(err)
	}
	requireGroupE2EE(t, true)
	if code, resp := callJSON(t, "PUT", "/api/messages/"+msgID, tok, map[string]interface{}{"content": `{"type":3,"ciphertext":"b"}`}); code != http.StatusOK {
		t.Errorf("a direct message edit was refused: %d %s", code, resp.Error)
	}
}
