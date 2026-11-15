package store

// Wire types. Field names are the API contract in docs/API.md.

type Participant struct {
	ID              string `json:"id"`
	Name            string `json:"name"`
	FirstName       string `json:"first_name"`
	Number          string `json:"number"`
	FormattedNumber string `json:"formatted_number"`
	IsMe            bool   `json:"is_me"`
	AvatarColor     string `json:"avatar_color"`
}

type Conversation struct {
	ID            string        `json:"id"`
	Seq           int64         `json:"seq"`
	Name          string        `json:"name"`
	IsGroup       bool          `json:"is_group"`
	Protocol      string        `json:"protocol"`
	Status        string        `json:"status"`
	ReadOnly      bool          `json:"read_only"`
	Unread        bool          `json:"unread"`
	Pinned        bool          `json:"pinned"`
	LastTS        int64         `json:"last_ts"`
	Snippet       string        `json:"snippet"`
	SnippetFromMe bool          `json:"snippet_from_me"`
	SnippetSender string        `json:"snippet_sender"`
	AvatarColor   string        `json:"avatar_color"`
	Participants  []Participant `json:"participants"`
	Deleted       bool          `json:"deleted"`
	// Relay-only state (kept on the hub, shared by every Mac; Google's
	// protocol can't set these on the phone). Unread and Pinned above are
	// the effective values; PhoneUnread/PhonePinned are what the phone says.
	MarkedUnread bool `json:"marked_unread"`
	Muted        bool `json:"muted"`
	PhoneUnread  bool `json:"phone_unread"`
	PhonePinned  bool `json:"phone_pinned"`
}

type Attachment struct {
	Index        int    `json:"index"`
	Kind         string `json:"kind"`
	Mime         string `json:"mime"`
	Name         string `json:"name"`
	Size         int64  `json:"size"`
	Width        int64  `json:"width"`
	Height       int64  `json:"height"`
	HasThumbnail bool   `json:"has_thumbnail"`
}

type Reaction struct {
	Emoji          string   `json:"emoji"`
	ParticipantIDs []string `json:"participant_ids"`
	FromMe         bool     `json:"from_me"`
}

type Message struct {
	ID             string       `json:"id"`
	Seq            int64        `json:"seq"`
	ConversationID string       `json:"conversation_id"`
	SenderID       string       `json:"sender_id"`
	SenderName     string       `json:"sender_name"`
	FromMe         bool         `json:"from_me"`
	TS             int64        `json:"ts"`
	Status         string       `json:"status"`
	StatusText     string       `json:"status_text"`
	Protocol       string       `json:"protocol"`
	Text           string       `json:"text"`
	Subject        string       `json:"subject"`
	Attachments    []Attachment `json:"attachments"`
	Reactions      []Reaction   `json:"reactions"`
	ReplyToID      string       `json:"reply_to_id"`
	TmpID          string       `json:"tmp_id"`
	Deleted        bool         `json:"deleted"`
}

// PendingID is the id of the placeholder row for an outgoing message that the
// phone hasn't echoed yet.
func PendingID(tmpID string) string { return "tmp:" + tmpID }
