package services

import (
	"context"
	"encoding/json"
	"fmt"
	"sort"
	"strings"

	"github.com/commandlinecoding/elephant/server/models"
	"github.com/commandlinecoding/elephant/server/repository"
)

// maxCopies is the most copies one message can carry: up to 5 devices for the
// receiver and 4 other devices of the sender.
const maxCopies = 10

// copyPlan is a direct message sent with one copy per device, checked and
// sorted into where each copy goes.
type copyPlan struct {
	// ContentDevice and Content are the first receiver device's copy, which is
	// kept as the message's own content.
	ContentDevice int
	Content       string
	// Receiver and Sync are every copy for the receiver's devices (including
	// the first) and for the sender's own other devices.
	Receiver []models.MessageCopy
	Sync     []models.MessageCopy
}

// Others are the copies stored in message_copies: everything but the first.
func (p *copyPlan) Others() []models.MessageCopy {
	var out []models.MessageCopy
	for _, c := range p.Receiver {
		if c.Device != p.ContentDevice {
			out = append(out, c)
		}
	}
	return append(out, p.Sync...)
}

// sendRefusal is why a direct message wasn't accepted, as the frame the sender
// is sent.
type sendRefusal struct {
	frame []byte
}

func refusalFrame(code, text string, msg models.WSMessage, devices map[string][]int) *sendRefusal {
	m := map[string]interface{}{
		"type":        "error",
		"error_code":  code,
		"error":       text,
		"message_id":  msg.MessageID,
		"receiver_id": msg.ReceiverID,
	}
	if devices != nil {
		m["devices"] = devices
	}
	b, _ := json.Marshal(m)
	return &sendRefusal{frame: b}
}

type deviceLister func(ctx context.Context, userID string) ([]int, error)

func listDevicesFromDB(ctx context.Context, userID string) ([]int, error) {
	return repository.NewE2EERepository().DeviceNumbers(ctx, userID)
}

// planDirectCopies checks a direct message against the devices the two accounts
// have right now. It returns:
//
//   - a nil plan and nil refusal for a message that needs no copies: the usual
//     one, from and to accounts that have one device;
//   - a refusal ("devices_changed") if the copies are not for exactly the
//     devices there are now, with the current lists, so the app can fetch the
//     new bundles and send again;
//   - a refusal ("update_required") if copies are needed and the sender's app
//     didn't send them, so a message never reaches only one of several devices.
func planDirectCopies(ctx context.Context, list deviceLister, senderID string, senderDevice int, msg models.WSMessage) (*copyPlan, *sendRefusal) {
	receiver, err := list(ctx, msg.ReceiverID)
	if err != nil {
		return nil, refusalFrame("send_failed", "Couldn't send that message. Try again.", msg, nil)
	}
	senderAll, err := list(ctx, senderID)
	if err != nil {
		return nil, refusalFrame("send_failed", "Couldn't send that message. Try again.", msg, nil)
	}
	var own []int // the sender's other devices
	for _, d := range senderAll {
		if d != senderDevice {
			own = append(own, d)
		}
	}
	toSelf := msg.ReceiverID == senderID
	if toSelf {
		// A note to yourself goes to your other devices, as the receiver's.
		receiver, own = own, nil
	}

	if len(msg.Copies) == 0 {
		if len(receiver) > 1 || len(own) > 0 {
			return nil, refusalFrame("update_required", "Update Elephant to message this person", msg, nil)
		}
		return nil, nil
	}

	devices := map[string][]int{msg.ReceiverID: receiver}
	if !toSelf {
		devices[senderID] = append([]int{senderDevice}, own...)
		sort.Ints(devices[senderID])
	}
	mismatch := func() *sendRefusal {
		return refusalFrame("devices_changed", "This person's devices changed. Sending again.", msg, devices)
	}

	if len(msg.Copies) > maxCopies || msg.MessageID == "" {
		return nil, refusalFrame("send_failed", "That message couldn't be sent", msg, nil)
	}
	want := map[string]bool{}
	for _, d := range receiver {
		want[copyKey(msg.ReceiverID, d)] = true
	}
	for _, d := range own {
		want[copyKey(senderID, d)] = true
	}
	plan := &copyPlan{}
	seen := map[string]bool{}
	for _, c := range msg.Copies {
		k := copyKey(c.UserID, c.Device)
		if strings.TrimSpace(c.Content) == "" || seen[k] {
			return nil, refusalFrame("send_failed", "That message couldn't be sent", msg, nil)
		}
		seen[k] = true
		if !want[k] {
			return nil, mismatch()
		}
		// Use the account's own ID, whatever the case the app wrote it in.
		if strings.EqualFold(c.UserID, msg.ReceiverID) {
			c.UserID = msg.ReceiverID
			plan.Receiver = append(plan.Receiver, c)
		} else {
			c.UserID = senderID
			plan.Sync = append(plan.Sync, c)
		}
	}
	if len(seen) != len(want) {
		return nil, mismatch()
	}
	if len(plan.Receiver) == 0 {
		return nil, refusalFrame("send_failed", "This person has no device to send to", msg, nil)
	}
	sort.Slice(plan.Receiver, func(i, j int) bool { return plan.Receiver[i].Device < plan.Receiver[j].Device })
	plan.ContentDevice, plan.Content = plan.Receiver[0].Device, plan.Receiver[0].Content
	return plan, nil
}

func copyKey(user string, device int) string {
	return fmt.Sprintf("%s/%d", strings.ToLower(user), device)
}

// multiDeviceInvolved reports whether either account has more than one device, which
// the REST send route, that carries no copies, can't serve.
func multiDeviceInvolved(ctx context.Context, list deviceLister, a, b string) (bool, error) {
	for _, id := range []string{a, b} {
		devices, err := list(ctx, id)
		if err != nil {
			return false, err
		}
		if len(devices) > 1 {
			return true, nil
		}
	}
	return false, nil
}

// MultiDeviceInvolved is multiDeviceInvolved with the real device lists.
func MultiDeviceInvolved(ctx context.Context, a, b string) (bool, error) {
	return multiDeviceInvolved(ctx, listDevicesFromDB, a, b)
}
