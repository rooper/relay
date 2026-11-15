package gm

import (
	"strings"
	"testing"

	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"

	"relay/hub/internal/store"
)

func ctxFor(group bool) ConvContext {
	return NewConvContext(&store.Conversation{
		IsGroup: group,
		Participants: []store.Participant{
			{ID: "1", Name: "Me", IsMe: true},
			{ID: "5", Name: "Mom", Number: "+15551234567"},
		},
	}, map[string]bool{"99": true})
}

func status(s gmproto.MessageStatusType) *gmproto.MessageStatus {
	return &gmproto.MessageStatus{Status: s}
}

func TestConvertIncomingTextWithMediaAndReaction(t *testing.T) {
	m := &gmproto.Message{
		MessageID:      "m1",
		ConversationID: "c1",
		ParticipantID:  "5",
		Timestamp:      1730000000000000,
		Type:           4,
		MessageStatus:  status(gmproto.MessageStatusType_INCOMING_COMPLETE),
		MessageInfo: []*gmproto.MessageInfo{
			{Data: &gmproto.MessageInfo_MediaContent{MediaContent: &gmproto.MediaContent{
				MediaID: "x", MimeType: "image/jpeg", MediaName: "a.jpg", Size: 10,
				Dimensions: &gmproto.Dimensions{Width: 4, Height: 3}, ThumbnailMediaID: "t",
			}}},
			{Data: &gmproto.MessageInfo_MessageContent{MessageContent: &gmproto.MessageContent{Content: "look"}}},
		},
		Reactions: []*gmproto.ReactionEntry{
			{Data: &gmproto.ReactionData{Unicode: "❤️"}, ParticipantIDs: []string{"1"}},
			{Data: &gmproto.ReactionData{Type: gmproto.EmojiType_LIKE}, ParticipantIDs: []string{"5"}},
		},
		ReplyMessage: &gmproto.ReplyMessage{MessageID: "m0"},
	}
	out := ConvertMessage(m, ctxFor(false))
	if out == nil {
		t.Fatal("nil")
	}
	if out.FromMe || out.Status != "received" || out.Protocol != "rcs" || out.Text != "look" || out.SenderName != "Mom" {
		t.Fatalf("bad basics: %+v", out)
	}
	if len(out.Attachments) != 1 || out.Attachments[0].Index != 0 || out.Attachments[0].Kind != "image" ||
		!out.Attachments[0].HasThumbnail || out.Attachments[0].Width != 4 {
		t.Fatalf("bad attachment: %+v", out.Attachments)
	}
	if len(out.Reactions) != 2 || !out.Reactions[0].FromMe || out.Reactions[1].FromMe || out.Reactions[1].Emoji == "" {
		t.Fatalf("bad reactions: %+v", out.Reactions)
	}
	if out.ReplyToID != "m0" {
		t.Fatal("reply lost")
	}
}

func TestConvertOutgoingStatuses(t *testing.T) {
	cases := map[gmproto.MessageStatusType]string{
		gmproto.MessageStatusType_OUTGOING_COMPLETE:       "sent",
		gmproto.MessageStatusType_OUTGOING_DELIVERED:      "delivered",
		gmproto.MessageStatusType_OUTGOING_DISPLAYED:      "read",
		gmproto.MessageStatusType_OUTGOING_SENDING:        "sending",
		gmproto.MessageStatusType_OUTGOING_FAILED_GENERIC: "failed",
	}
	for st, want := range cases {
		out := ConvertMessage(&gmproto.Message{MessageID: "m", Type: 1, MessageStatus: status(st)}, ctxFor(false))
		if !out.FromMe || out.Status != want || out.Protocol != "sms" {
			t.Errorf("%s: got from_me=%v status=%s proto=%s", st, out.FromMe, out.Status, out.Protocol)
		}
		if want == "failed" && out.StatusText == "" {
			t.Errorf("failed message needs status_text")
		}
	}
	if ConvertMessage(&gmproto.Message{MessageStatus: status(gmproto.MessageStatusType_OUTGOING_DRAFT)}, ctxFor(false)) != nil {
		t.Error("drafts must be skipped")
	}
}

func TestConvertTombstonesAndDeletes(t *testing.T) {
	// Protocol switch lines are noise in DMs but shown in groups.
	sw := &gmproto.Message{MessageID: "t", MessageStatus: status(gmproto.MessageStatusType_TOMBSTONE_PROTOCOL_SWITCH_TO_TEXT)}
	if ConvertMessage(sw, ctxFor(false)) != nil {
		t.Error("protocol switch should be hidden in DMs")
	}
	if out := ConvertMessage(sw, ctxFor(true)); out == nil || out.Status != "info" || out.Text == "" {
		t.Errorf("protocol switch in group should be an info row: %+v", out)
	}
	left := &gmproto.Message{MessageID: "l", ParticipantID: "5", MessageStatus: status(gmproto.MessageStatusType_TOMBSTONE_PARTICIPANT_LEFT)}
	if out := ConvertMessage(left, ctxFor(true)); out.Text != "Mom left the conversation" {
		t.Errorf("got %q", out.Text)
	}
	del := &gmproto.Message{MessageID: "d", MessageStatus: status(gmproto.MessageStatusType_MESSAGE_DELETED)}
	if out := ConvertMessage(del, ctxFor(false)); !out.Deleted {
		t.Error("deleted message should be marked deleted")
	}
	pend := &gmproto.Message{MessageID: "p", MessageStatus: status(gmproto.MessageStatusType_INCOMING_YET_TO_MANUAL_DOWNLOAD)}
	if out := ConvertMessage(pend, ctxFor(false)); out.Status != "pending_download" || !strings.Contains(out.StatusText, "Auto-download is off") {
		t.Errorf("got %s %q", out.Status, out.StatusText)
	}
	auto := &gmproto.Message{MessageID: "a", MessageStatus: status(gmproto.MessageStatusType_INCOMING_AUTO_DOWNLOADING)}
	if out := ConvertMessage(auto, ctxFor(false)); out.Status != "pending_download" || out.StatusText != "Your phone is downloading this message" {
		t.Errorf("got %s %q", out.Status, out.StatusText)
	}
	big := &gmproto.Message{MessageID: "b", MessageStatus: status(gmproto.MessageStatusType_INCOMING_DOWNLOAD_FAILED_TOO_LARGE)}
	if out := ConvertMessage(big, ctxFor(false)); out.Status != "download_failed" || !strings.HasSuffix(out.StatusText, "too large") {
		t.Errorf("got %s %q", out.Status, out.StatusText)
	}
}

func TestConvertConversation(t *testing.T) {
	c := &gmproto.Conversation{
		ConversationID:       "c1",
		Name:                 "Mom",
		Type:                 gmproto.ConversationType_RCS,
		Status:               gmproto.ConversationStatus_KEEP_ARCHIVED,
		Unread:               true,
		LastMessageTimestamp: 42,
		LatestMessage:        &gmproto.LatestMessage{DisplayContent: "hi", FromMe: 1},
		Participants: []*gmproto.Participant{
			{ID: &gmproto.SmallInfo{ParticipantID: "5", Number: "+1555"}, FullName: "Mom", FormattedNumber: "(555)"},
			{ID: &gmproto.SmallInfo{ParticipantID: "1"}, IsMe: true},
		},
	}
	out := ConvertConversation(c)
	if out.Protocol != "rcs" || out.Status != "archived" || !out.Unread || out.LastTS != 42 || !out.SnippetFromMe ||
		len(out.Participants) != 2 || out.Participants[0].Number != "+1555" || !out.Participants[1].IsMe {
		t.Fatalf("bad conversion: %+v", out)
	}
	c.Status = gmproto.ConversationStatus_DELETED
	if !ConvertConversation(c).Deleted {
		t.Fatal("deleted status should set deleted")
	}
}
