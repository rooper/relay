package gm

import (
	"strings"

	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"

	"relay/hub/internal/store"
)

// ConvertConversation maps a Google conversation to the wire type.
func ConvertConversation(c *gmproto.Conversation) *store.Conversation {
	out := &store.Conversation{
		ID:            c.GetConversationID(),
		Name:          c.GetName(),
		IsGroup:       c.GetIsGroupChat(),
		Protocol:      "sms",
		Status:        convStatus(c.GetStatus()),
		ReadOnly:      c.GetReadOnly(),
		Unread:        c.GetUnread(),
		Pinned:        c.GetPinned(),
		LastTS:        c.GetLastMessageTimestamp(),
		Snippet:       c.GetLatestMessage().GetDisplayContent(),
		SnippetFromMe: c.GetLatestMessage().GetFromMe() == 1,
		SnippetSender: c.GetLatestMessage().GetDisplayName(),
		AvatarColor:   c.GetAvatarHexColor(),
		Participants:  []store.Participant{},
	}
	if c.GetType() == gmproto.ConversationType_RCS {
		out.Protocol = "rcs"
	}
	if out.Status == "deleted" {
		out.Deleted = true
	}
	for _, p := range c.GetParticipants() {
		out.Participants = append(out.Participants, store.Participant{
			ID:              p.GetID().GetParticipantID(),
			Name:            p.GetFullName(),
			FirstName:       p.GetFirstName(),
			Number:          p.GetID().GetNumber(),
			FormattedNumber: p.GetFormattedNumber(),
			IsMe:            p.GetIsMe(),
			AvatarColor:     p.GetAvatarHexColor(),
		})
	}
	return out
}

func convStatus(s gmproto.ConversationStatus) string {
	switch s {
	case gmproto.ConversationStatus_ACTIVE, gmproto.ConversationStatus_UNKNOWN_CONVERSATION_STATUS:
		return "active"
	case gmproto.ConversationStatus_ARCHIVED, gmproto.ConversationStatus_KEEP_ARCHIVED:
		return "archived"
	case gmproto.ConversationStatus_DELETED, gmproto.ConversationStatus_TRASH_FOLDER:
		return "deleted"
	case gmproto.ConversationStatus_SPAM_FOLDER:
		return "spam"
	case gmproto.ConversationStatus_BLOCKED_FOLDER:
		return "blocked"
	default:
		return "other"
	}
}

// ConvContext is what message conversion needs to know about the chat.
type ConvContext struct {
	IsGroup      bool
	Participants map[string]store.Participant // by participant id
	SelfIDs      map[string]bool
}

func NewConvContext(c *store.Conversation, selfIDs map[string]bool) ConvContext {
	cc := ConvContext{Participants: map[string]store.Participant{}, SelfIDs: map[string]bool{}}
	for id := range selfIDs {
		cc.SelfIDs[id] = true
	}
	if c != nil {
		cc.IsGroup = c.IsGroup
		for _, p := range c.Participants {
			cc.Participants[p.ID] = p
			if p.IsMe {
				cc.SelfIDs[p.ID] = true
			}
		}
	}
	return cc
}

// ConvertMessage maps a Google message to the wire type. It returns nil for
// messages the UI should never show (drafts, noise system lines).
func ConvertMessage(m *gmproto.Message, cc ConvContext) *store.Message {
	status := m.GetMessageStatus().GetStatus()
	if status == gmproto.MessageStatusType_OUTGOING_DRAFT || shouldIgnoreStatus(status, !cc.IsGroup) {
		return nil
	}
	out := &store.Message{
		ID:             m.GetMessageID(),
		ConversationID: m.GetConversationID(),
		SenderID:       m.GetParticipantID(),
		TS:             m.GetTimestamp(),
		Subject:        m.GetSubject(),
		ReplyToID:      m.GetReplyMessage().GetMessageID(),
		TmpID:          m.GetTmpID(),
		Attachments:    []store.Attachment{},
		Reactions:      []store.Reaction{},
	}
	switch m.GetType() {
	case 1:
		out.Protocol = "sms"
	case 2, 3:
		out.Protocol = "mms"
	default:
		out.Protocol = "rcs"
	}
	if sp := m.GetSenderParticipant(); sp != nil && sp.GetFullName() != "" {
		out.SenderName = sp.GetFullName()
	} else if p, ok := cc.Participants[out.SenderID]; ok {
		out.SenderName = p.Name
	}

	var texts []string
	for i, info := range m.GetMessageInfo() {
		switch data := info.GetData().(type) {
		case *gmproto.MessageInfo_MessageContent:
			if t := data.MessageContent.GetContent(); t != "" {
				texts = append(texts, t)
			}
		case *gmproto.MessageInfo_MediaContent:
			mc := data.MediaContent
			out.Attachments = append(out.Attachments, store.Attachment{
				Index:        i,
				Kind:         mediaKind(mc.GetMimeType()),
				Mime:         mc.GetMimeType(),
				Name:         mc.GetMediaName(),
				Size:         mc.GetSize(),
				Width:        mc.GetDimensions().GetWidth(),
				Height:       mc.GetDimensions().GetHeight(),
				HasThumbnail: mc.GetThumbnailMediaID() != "",
			})
		}
	}
	out.Text = strings.Join(texts, "\n")

	for _, r := range m.GetReactions() {
		emoji := r.GetData().GetUnicode()
		if emoji == "" {
			emoji = r.GetData().GetType().Unicode()
		}
		if emoji == "" {
			continue
		}
		rx := store.Reaction{Emoji: emoji, ParticipantIDs: append([]string{}, r.GetParticipantIDs()...)}
		for _, id := range rx.ParticipantIDs {
			if cc.SelfIDs[id] {
				rx.FromMe = true
			}
		}
		out.Reactions = append(out.Reactions, rx)
	}

	s := int32(status)
	switch {
	case status == gmproto.MessageStatusType_MESSAGE_DELETED,
		status == gmproto.MessageStatusType_OUTGOING_DELETED,
		status == gmproto.MessageStatusType_INCOMING_DELETED:
		out.Deleted = true
		out.Status = "info"
		out.FromMe = s < 100
	case s >= 1 && s < 100:
		out.FromMe = true
		out.Status, out.StatusText = outgoingStatus(m.GetMessageStatus())
	case s >= 100 && s < 200:
		out.Status, out.StatusText = incomingStatus(m.GetMessageStatus())
	case s >= 200 && s < 300:
		out.Status = "info"
		if out.Text == "" {
			out.Text = tombstoneText(status, out.SenderName)
		}
	default:
		out.Status = "received"
		out.FromMe = cc.SelfIDs[out.SenderID]
	}
	return out
}

func mediaKind(mime string) string {
	switch {
	case strings.HasPrefix(mime, "image/"):
		return "image"
	case strings.HasPrefix(mime, "video/"):
		return "video"
	case strings.HasPrefix(mime, "audio/"):
		return "audio"
	default:
		return "file"
	}
}

func outgoingStatus(ms *gmproto.MessageStatus) (string, string) {
	switch ms.GetStatus() {
	case gmproto.MessageStatusType_OUTGOING_COMPLETE, gmproto.MessageStatusType_OUTGOING_NOT_DELIVERED_YET:
		return "sent", ""
	case gmproto.MessageStatusType_OUTGOING_DELIVERED:
		return "delivered", ""
	case gmproto.MessageStatusType_OUTGOING_DISPLAYED:
		return "read", ""
	case gmproto.MessageStatusType_OUTGOING_YET_TO_SEND,
		gmproto.MessageStatusType_OUTGOING_SEND_AFTER_PROCESSING,
		gmproto.MessageStatusType_OUTGOING_SENDING,
		gmproto.MessageStatusType_OUTGOING_RESENDING,
		gmproto.MessageStatusType_OUTGOING_AWAITING_RETRY,
		gmproto.MessageStatusType_OUTGOING_VALIDATING,
		gmproto.MessageStatusType_OUTGOING_SCHEDULED,
		gmproto.MessageStatusType_OUTGOING_REVOCATION_PENDING:
		return "sending", ""
	default:
		return "failed", failureText(ms)
	}
}

func incomingStatus(ms *gmproto.MessageStatus) (string, string) {
	switch ms.GetStatus() {
	case gmproto.MessageStatusType_INCOMING_COMPLETE,
		gmproto.MessageStatusType_INCOMING_DELIVERED,
		gmproto.MessageStatusType_INCOMING_DISPLAYED:
		return "received", ""
	// MMS (and some RCS media) arrive as a placeholder the phone then
	// downloads; the finished message replaces it under the same id.
	case gmproto.MessageStatusType_INCOMING_YET_TO_MANUAL_DOWNLOAD:
		return "pending_download", "Auto-download is off for this message. Download it in Messages on your phone."
	case gmproto.MessageStatusType_INCOMING_RETRYING_MANUAL_DOWNLOAD,
		gmproto.MessageStatusType_INCOMING_MANUAL_DOWNLOADING,
		gmproto.MessageStatusType_INCOMING_RETRYING_AUTO_DOWNLOAD,
		gmproto.MessageStatusType_INCOMING_AUTO_DOWNLOADING,
		gmproto.MessageStatusType_INCOMING_AWAITING_AUTO_DOWNLOAD:
		return "pending_download", "Your phone is downloading this message"
	case gmproto.MessageStatusType_INCOMING_DOWNLOAD_FAILED:
		return "download_failed", "Your phone couldn't download this message"
	case gmproto.MessageStatusType_INCOMING_DOWNLOAD_FAILED_TOO_LARGE:
		return "download_failed", "Your phone couldn't download this message: it's too large"
	case gmproto.MessageStatusType_INCOMING_DOWNLOAD_FAILED_SIM_HAS_NO_DATA:
		return "download_failed", "Your phone couldn't download this message: no mobile data connection"
	case gmproto.MessageStatusType_INCOMING_DOWNLOAD_CANCELED:
		return "download_failed", "The download was canceled on your phone"
	case gmproto.MessageStatusType_INCOMING_DOWNLOAD_RESTRICTED:
		return "download_failed", "Your phone isn't allowed to download this message"
	default:
		return "download_failed", failureText(ms)
	}
}

func failureText(ms *gmproto.MessageStatus) string {
	if t := ms.GetErrMsg(); t != "" {
		return t
	}
	if t := ms.GetStatusText(); t != "" {
		return t
	}
	name := ms.GetStatus().String()
	name = strings.TrimPrefix(name, "MESSAGE_STATUS_")
	name = strings.TrimPrefix(name, "OUTGOING_")
	name = strings.TrimPrefix(name, "INCOMING_")
	return strings.ToLower(strings.ReplaceAll(name, "_", " "))
}

func tombstoneText(s gmproto.MessageStatusType, who string) string {
	if who == "" {
		who = "Someone"
	}
	switch s {
	case gmproto.MessageStatusType_TOMBSTONE_PARTICIPANT_JOINED,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_ENCRYPTED_GROUP_PARTICIPANT_JOINED,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_RCS_GROUP_JOINED_BY_LINK:
		return who + " joined the conversation"
	case gmproto.MessageStatusType_TOMBSTONE_PARTICIPANT_LEFT,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_ENCRYPTED_GROUP_PARTICIPANT_LEFT:
		return who + " left the conversation"
	case gmproto.MessageStatusType_TOMBSTONE_SELF_LEFT,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_ENCRYPTED_GROUP_SELF_LEFT:
		return "You left the conversation"
	case gmproto.MessageStatusType_TOMBSTONE_SELF_REMOVED_FROM_GROUP,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_SELF_REMOVED_FROM_ENCRYPTED_GROUP:
		return "You were removed from the conversation"
	case gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_PARTICIPANT_REMOVED_FROM_GROUP,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_PARTICIPANT_REMOVED_FROM_ENCRYPTED_GROUP:
		return who + " was removed from the conversation"
	case gmproto.MessageStatusType_TOMBSTONE_GROUP_RENAMED_LOCAL,
		gmproto.MessageStatusType_TOMBSTONE_GROUP_RENAMED_GLOBAL:
		return "The conversation was renamed"
	case gmproto.MessageStatusType_TOMBSTONE_GROUP_NAME_CLEARED_GLOBAL:
		return "The conversation name was removed"
	case gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_GROUP_ICON_CHANGED_GLOBAL:
		return "The group photo was changed"
	case gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_GROUP_ICON_CLEARED_GLOBAL:
		return "The group photo was removed"
	case gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_MISSED_VIDEO_CALL:
		return "Missed video call"
	case gmproto.MessageStatusType_TOMBSTONE_PROTOCOL_SWITCH_TO_TEXT,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_PROTOCOL_SWITCH_E2EE_TO_TEXT:
		return "Now texting with SMS/MMS"
	case gmproto.MessageStatusType_TOMBSTONE_PROTOCOL_SWITCH_TO_RCS,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_PROTOCOL_SWITCH_E2EE_TO_RCS:
		return "Now chatting with RCS"
	case gmproto.MessageStatusType_TOMBSTONE_PROTOCOL_SWITCH_TO_ENCRYPTED_RCS,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_PROTOCOL_SWITCH_TEXT_TO_E2EE,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_PROTOCOL_SWITCH_RCS_TO_E2EE:
		return "Now chatting with end-to-end encrypted RCS"
	default:
		name := strings.TrimPrefix(s.String(), "MESSAGE_STATUS_")
		name = strings.TrimPrefix(name, "TOMBSTONE_")
		return strings.ToLower(strings.ReplaceAll(name, "_", " "))
	}
}

// shouldIgnoreStatus mirrors the bridge: protocol/creation lines are noise in
// DMs, and some group lines are always noise.
func shouldIgnoreStatus(status gmproto.MessageStatusType, isDM bool) bool {
	switch status {
	case gmproto.MessageStatusType_TOMBSTONE_PROTOCOL_SWITCH_TO_TEXT,
		gmproto.MessageStatusType_TOMBSTONE_PROTOCOL_SWITCH_TO_RCS,
		gmproto.MessageStatusType_TOMBSTONE_PROTOCOL_SWITCH_TO_ENCRYPTED_RCS,
		gmproto.MessageStatusType_TOMBSTONE_PROTOCOL_SWITCH_TO_ENCRYPTED_RCS_INFO,
		gmproto.MessageStatusType_TOMBSTONE_ONE_ON_ONE_SMS_CREATED,
		gmproto.MessageStatusType_TOMBSTONE_ONE_ON_ONE_RCS_CREATED,
		gmproto.MessageStatusType_TOMBSTONE_ENCRYPTED_ONE_ON_ONE_RCS_CREATED,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_PROTOCOL_SWITCH_TEXT_TO_E2EE,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_PROTOCOL_SWITCH_E2EE_TO_TEXT,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_PROTOCOL_SWITCH_RCS_TO_E2EE,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_PROTOCOL_SWITCH_E2EE_TO_RCS:
		return isDM
	case gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_ENCRYPTED_GROUP_CREATED,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_GROUP_PROTOCOL_SWITCH_E2EE_TO_RCS,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_GROUP_PROTOCOL_SWITCH_RCS_TO_E2EE,
		gmproto.MessageStatusType_TOMBSTONE_RCS_GROUP_CREATED,
		gmproto.MessageStatusType_TOMBSTONE_MMS_GROUP_CREATED,
		gmproto.MessageStatusType_TOMBSTONE_SMS_BROADCAST_CREATED,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_PARTICIPANT_THEME_CHANGE,
		gmproto.MessageStatusType_TOMBSTONE_SHOW_LINK_PREVIEWS,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_ACTIVE_SELF_IDENTITY_CHANGED:
		return true
	default:
		return false
	}
}
