package gm

import (
	"context"
	"fmt"
	"strings"

	"go.mau.fi/util/ptr"

	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"

	"relay/hub/internal/store"
)

// ConversationAction applies one of the conversation menu actions.
//
// Relay-only (kept on the hub, shared by every Mac, no request to Google;
// the protocol can't set these on the phone): mark_unread, pin, unpin,
// mute, unmute.
//
// Sent to the phone: archive, unarchive, delete, block.
func (m *Manager) ConversationAction(ctx context.Context, convID, action string) error {
	t, f := true, false
	local := func(fn func(*store.ConvLocal)) error { return m.store.UpdateLocal(ctx, convID, fn) }
	switch action {
	case "mark_unread":
		return local(func(l *store.ConvLocal) { l.MarkedUnread = true })
	case "pin":
		return local(func(l *store.ConvLocal) { l.Pinned = &t })
	case "unpin":
		return local(func(l *store.ConvLocal) { l.Pinned = &f })
	case "mute":
		return local(func(l *store.ConvLocal) { l.Muted = true })
	case "unmute":
		return local(func(l *store.ConvLocal) { l.Muted = false })
	case "archive", "unarchive", "delete", "block":
	default:
		return fmt.Errorf("unknown conversation action %q", action)
	}

	conv, _, err := m.store.GetConversation(ctx, convID)
	if err != nil {
		return err
	}
	c := m.cli()
	if c == nil || !m.connected() {
		return ErrNotConnected
	}
	switch action {
	case "archive", "unarchive":
		status, newStatus := gmproto.ConversationStatus_ARCHIVED, "archived"
		if action == "unarchive" {
			status, newStatus = gmproto.ConversationStatus_ACTIVE, "active"
		}
		resp, err := c.UpdateConversation(ctx, &gmproto.UpdateConversationRequest{
			ConversationID: convID,
			Data: &gmproto.UpdateConversationRequest_UpdateData{UpdateData: &gmproto.UpdateConversationData{
				ConversationID: convID,
				Data:           &gmproto.UpdateConversationData_Status{Status: status},
			}},
		})
		if err != nil {
			return err
		}
		if !resp.GetSuccess() {
			return fmt.Errorf("%w: your phone didn't %s the conversation", ErrPhoneRejected, action)
		}
		return m.store.SetConversationStatus(ctx, convID, newStatus)
	case "delete":
		// Same request the bridge sends; 1:1 chats need the other number.
		if err := c.DeleteConversation(ctx, convID, dmPhone(conv)); err != nil {
			return err
		}
		return m.store.SetConversationStatus(ctx, convID, "deleted")
	case "block":
		resp, err := c.UpdateConversation(ctx, &gmproto.UpdateConversationRequest{
			Action:         gmproto.ConversationActionStatus_BLOCK,
			ConversationID: convID,
			Action5:        &gmproto.ConversationAction5{Field2: true},
			Data: &gmproto.UpdateConversationRequest_DeleteData{DeleteData: &gmproto.DeleteConversationData{
				ConversationID: convID,
				Phone:          ptr.NonZero(dmPhone(conv)),
			}},
		})
		if err != nil {
			return err
		}
		if !resp.GetSuccess() {
			return fmt.Errorf("%w: your phone didn't block this conversation", ErrPhoneRejected)
		}
		return m.store.SetConversationStatus(ctx, convID, "blocked")
	}
	return nil
}

// dmPhone is the other person's number in a 1:1 chat, "" for groups.
func dmPhone(c *store.Conversation) string {
	if c.IsGroup {
		return ""
	}
	for _, p := range c.Participants {
		if !p.IsMe && p.Number != "" {
			return p.Number
		}
	}
	return ""
}

// DeleteMessage deletes a message on the phone (a pending or failed send
// that never reached it is just removed).
func (m *Manager) DeleteMessage(ctx context.Context, msgID string) error {
	if _, _, err := m.store.GetMessage(ctx, msgID); err != nil {
		return err
	}
	if strings.HasPrefix(msgID, "tmp:") {
		return m.store.TombstoneMessage(ctx, msgID)
	}
	c := m.cli()
	if c == nil || !m.connected() {
		return ErrNotConnected
	}
	resp, err := c.DeleteMessage(ctx, msgID)
	if err != nil {
		return err
	}
	if !resp.GetSuccess() {
		return fmt.Errorf("%w: your phone didn't delete the message", ErrPhoneRejected)
	}
	return m.store.TombstoneMessage(ctx, msgID)
}
