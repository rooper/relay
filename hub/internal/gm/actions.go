package gm

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"google.golang.org/protobuf/proto"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/util"

	"relay/hub/internal/store"
)

var ErrPhoneRejected = errors.New("your phone rejected the request")

// convInfo loads the stored Google conversation proto (needed for SIM and
// outgoing participant id).
func (m *Manager) convInfo(ctx context.Context, convID string) (*store.Conversation, *gmproto.Conversation, error) {
	conv, raw, err := m.store.GetConversation(ctx, convID)
	if errors.Is(err, store.ErrNotFound) {
		return nil, nil, ErrNoConversation
	} else if err != nil {
		return nil, nil, err
	}
	var gc gmproto.Conversation
	if len(raw) > 0 {
		if err := proto.Unmarshal(raw, &gc); err != nil {
			return nil, nil, fmt.Errorf("decode stored conversation: %w", err)
		}
	}
	return conv, &gc, nil
}

func (m *Manager) simPayload(gc *gmproto.Conversation) *gmproto.SIMPayload {
	m.mu.Lock()
	sim := m.sims[gc.GetDefaultOutgoingID()]
	m.mu.Unlock()
	if sim == nil {
		sim = gc.GetSimCard()
	}
	return sim.GetSIMData().GetSIMPayload()
}

type SendResult struct {
	TmpID     string `json:"tmp_id"`
	MessageID string `json:"message_id"`
}

// Media to attach to an outgoing message.
type OutgoingMedia struct {
	Data []byte
	Name string
	Mime string
}

// Send queues an outgoing message. The pending row appears immediately; the
// actual send runs in the background and any failure lands on that row.
func (m *Manager) Send(ctx context.Context, convID, text, replyTo string, media *OutgoingMedia) (*SendResult, error) {
	c := m.cli()
	if c == nil || !m.connected() {
		return nil, ErrNotConnected
	}
	conv, gc, err := m.convInfo(ctx, convID)
	if err != nil {
		return nil, err
	}
	if strings.TrimSpace(text) == "" && media == nil {
		return nil, errors.New("nothing to send")
	}
	tmpID := util.GenerateTmpID()
	pending := &store.Message{
		ID:             store.PendingID(tmpID),
		ConversationID: convID,
		FromMe:         true,
		TS:             time.Now().UnixMicro(),
		Status:         "sending",
		Protocol:       conv.Protocol,
		Text:           text,
		ReplyToID:      replyTo,
		TmpID:          tmpID,
		Attachments:    []store.Attachment{},
		Reactions:      []store.Reaction{},
	}
	if media != nil {
		pending.Attachments = append(pending.Attachments, store.Attachment{
			Index: 0, Kind: mediaKind(media.Mime), Mime: media.Mime, Name: media.Name, Size: int64(len(media.Data)),
		})
		// Cache the bytes so every Mac can show the attachment before the echo.
		if err := m.WriteMediaCache(pending.ID, 0, false, media.Mime, media.Data); err != nil {
			m.log.Err(err).Msg("Failed to cache outgoing media")
		}
	}
	if _, err := m.store.UpsertMessage(ctx, pending, nil); err != nil {
		return nil, err
	}
	go m.doSend(c, conv, gc, pending, media)
	return &SendResult{TmpID: tmpID, MessageID: pending.ID}, nil
}

var sendRetryBackoff = []time.Duration{3 * time.Second, 8 * time.Second, 20 * time.Second}

func (m *Manager) doSend(c *libgm.Client, conv *store.Conversation, gc *gmproto.Conversation, pending *store.Message, media *OutgoingMedia) {
	ctx, cancel := context.WithTimeout(m.ctx, 3*time.Minute)
	defer cancel()
	fail := func(text string) {
		pending.Status = "failed"
		pending.StatusText = text
		if _, err := m.store.UpsertMessage(ctx, pending, nil); err != nil {
			m.log.Err(err).Msg("Failed to mark send failed")
		}
	}
	req := &gmproto.SendMessageRequest{
		ConversationID: conv.ID,
		MessagePayload: &gmproto.MessagePayload{
			TmpID:          pending.TmpID,
			ConversationID: conv.ID,
			ParticipantID:  gc.GetDefaultOutgoingID(),
			TmpID2:         pending.TmpID,
		},
		SIMPayload: m.simPayload(gc),
		TmpID:      pending.TmpID,
	}
	if media != nil {
		mc, err := c.UploadMedia(ctx, media.Data, media.Name, media.Mime)
		if err != nil {
			fail("Uploading the attachment failed: " + err.Error())
			return
		}
		req.MessagePayload.MessageInfo = append(req.MessagePayload.MessageInfo, &gmproto.MessageInfo{
			Data: &gmproto.MessageInfo_MediaContent{MediaContent: mc},
		})
	}
	if strings.TrimSpace(pending.Text) != "" {
		req.MessagePayload.MessageInfo = append(req.MessagePayload.MessageInfo, &gmproto.MessageInfo{
			Data: &gmproto.MessageInfo_MessageContent{MessageContent: &gmproto.MessageContent{Content: pending.Text}},
		})
	}
	if pending.ReplyToID != "" && conv.Protocol == "rcs" {
		req.Reply = &gmproto.ReplyPayload{MessageID: pending.ReplyToID}
	}

	resp, err := c.SendMessage(ctx, req)
	for attempt := 0; err == nil && isTransientSendFailure(resp.GetStatus()) && attempt < len(sendRetryBackoff); attempt++ {
		m.log.Warn().Str("status", resp.GetStatus().String()).Int("attempt", attempt+1).Msg("Transient send failure, retrying")
		select {
		case <-ctx.Done():
			fail("Timed out sending")
			return
		case <-time.After(sendRetryBackoff[attempt]):
		}
		resp, err = c.SendMessage(ctx, req)
	}
	switch {
	case errors.Is(err, libgm.ErrPhoneNotResponding):
		// Google accepted it; the phone may still send it when it's back.
		// pendingLoop fails it if the phone comes back without sending it.
		pending.StatusText = statusWaitingForPhone
		if _, err := m.store.UpsertMessage(ctx, pending, nil); err != nil {
			m.log.Err(err).Msg("Failed to update pending message")
		}
	case err != nil:
		fail("Sending failed: " + err.Error())
	case resp.GetStatus() != gmproto.SendMessageResponse_SUCCESS:
		fail(fmt.Sprintf("Your phone rejected the message (%s)", resp.GetStatus().String()))
	}
}

func isTransientSendFailure(status gmproto.SendMessageResponse_Status) bool {
	return status == gmproto.SendMessageResponse_FAILURE_2 || status == gmproto.SendMessageResponse_FAILURE_3
}

const statusWaitingForPhone = "Waiting for your phone to respond"

var ErrNotRetryable = errors.New("only messages that weren't sent can be retried")

const (
	// A send the phone never picked up fails this long after the phone is
	// responding again (it would have sent it by then).
	waitingForPhoneGrace = 2 * time.Minute
	// Any send with no echo at all fails after this.
	pendingTimeout = 10 * time.Minute
)

// pendingLoop turns sends that will never be confirmed into visible
// failures. Local database only; nothing is sent to Google.
func (m *Manager) pendingLoop(ctx context.Context) {
	t := time.NewTicker(30 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			m.expireStalePending(ctx)
		}
	}
}

// expireStalePending flags sends that never got an echo.
func (m *Manager) expireStalePending(ctx context.Context) {
	pend, err := m.store.PendingMessages(ctx)
	if err != nil {
		m.log.Err(err).Msg("Failed to list pending messages")
		return
	}
	now := time.Now()
	phoneOK := m.connected() && m.Status().PhoneResponding
	stillPending := make(map[string]bool, len(pend))
	for _, p := range pend {
		if p.Status == "sending" {
			stillPending[p.ID] = true
		}
	}
	m.mu.Lock()
	sentAt := make(map[string]time.Time, len(m.sendStarted))
	for k, v := range m.sendStarted {
		if stillPending[k] {
			sentAt[k] = v
		} else {
			delete(m.sendStarted, k)
		}
	}
	m.mu.Unlock()
	for _, p := range pend {
		if p.Status != "sending" {
			continue
		}
		started := time.UnixMicro(p.TS)
		if t, ok := sentAt[p.ID]; ok {
			started = t // a retry restarts the clock
		}
		age := now.Sub(started)
		var why string
		switch {
		case p.StatusText == statusWaitingForPhone && phoneOK && age > waitingForPhoneGrace:
			why = "Your phone didn't send this message. Try Again to resend it."
		case age > pendingTimeout:
			why = "No confirmation from your phone after 10 minutes. It may not have been sent; check your phone before trying again."
		default:
			continue
		}
		p.Status = "failed"
		p.StatusText = why
		m.log.Warn().Str("message_id", p.ID).Dur("age", age).Msg("Send never confirmed; marking failed")
		if _, err := m.store.UpsertMessage(ctx, p, nil); err != nil {
			m.log.Err(err).Msg("Failed to expire pending message")
		}
	}
}

// RetrySend sends a failed (or stuck) message again with the same tmp id, so
// if the phone did get the first attempt it recognises the duplicate.
func (m *Manager) RetrySend(ctx context.Context, msgID string) error {
	pending, _, err := m.store.GetMessage(ctx, msgID)
	if err != nil {
		return err
	}
	if !strings.HasPrefix(pending.ID, "tmp:") || pending.Deleted {
		return ErrNotRetryable
	}
	c := m.cli()
	if c == nil || !m.connected() {
		return ErrNotConnected
	}
	conv, gc, err := m.convInfo(ctx, pending.ConversationID)
	if err != nil {
		return err
	}
	var media *OutgoingMedia
	if len(pending.Attachments) > 0 {
		a := pending.Attachments[0]
		data, mime, err := m.Media(ctx, pending.ID, 0, false)
		if err != nil {
			return fmt.Errorf("the attachment isn't on the hub any more; attach it again: %w", err)
		}
		media = &OutgoingMedia{Data: data, Name: a.Name, Mime: mime}
	}
	pending.Status = "sending"
	pending.StatusText = ""
	if _, err := m.store.UpsertMessage(ctx, pending, nil); err != nil {
		return err
	}
	m.mu.Lock()
	m.sendStarted[pending.ID] = time.Now()
	m.mu.Unlock()
	go m.doSend(c, conv, gc, pending, media)
	return nil
}

// MarkRead clears Relay's "marked unread" and, if the phone still has
// unread messages there, marks them read on the phone.
func (m *Manager) MarkRead(ctx context.Context, convID, msgID string) error {
	conv, _, err := m.store.GetConversation(ctx, convID)
	if err != nil && !errors.Is(err, store.ErrNotFound) {
		return err
	}
	if conv != nil && conv.MarkedUnread {
		if err := m.store.UpdateLocal(ctx, convID, func(l *store.ConvLocal) { l.MarkedUnread = false }); err != nil {
			return err
		}
	}
	if conv != nil && !conv.PhoneUnread {
		return nil // the phone already has it as read; nothing to send
	}
	c := m.cli()
	if c == nil || !m.connected() {
		return ErrNotConnected
	}
	return c.MarkRead(ctx, convID, msgID)
}

func (m *Manager) Typing(ctx context.Context, convID string) error {
	c := m.cli()
	if c == nil || !m.connected() {
		return ErrNotConnected
	}
	// Several Macs typing in the same chat share one indicator to Google.
	m.mu.Lock()
	if time.Since(m.lastTyping[convID]) < typingGap {
		m.mu.Unlock()
		return nil
	}
	m.lastTyping[convID] = time.Now()
	m.mu.Unlock()
	_, gc, err := m.convInfo(ctx, convID)
	if err != nil {
		return err
	}
	return c.SetTyping(ctx, convID, true, m.simPayload(gc))
}

func (m *Manager) React(ctx context.Context, msgID, emoji, action string) error {
	c := m.cli()
	if c == nil || !m.connected() {
		return ErrNotConnected
	}
	msg, _, err := m.store.GetMessage(ctx, msgID)
	if err != nil {
		return err
	}
	_, gc, err := m.convInfo(ctx, msg.ConversationID)
	if err != nil {
		return err
	}
	var act gmproto.SendReactionRequest_Action
	switch action {
	case "add":
		act = gmproto.SendReactionRequest_ADD
	case "remove":
		act = gmproto.SendReactionRequest_REMOVE
	case "switch":
		act = gmproto.SendReactionRequest_SWITCH
	default:
		return fmt.Errorf("unknown reaction action %q", action)
	}
	resp, err := c.SendReaction(ctx, &gmproto.SendReactionRequest{
		MessageID:    msgID,
		ReactionData: gmproto.MakeReactionData(emoji),
		Action:       act,
		SIMPayload:   m.simPayload(gc),
	})
	if err != nil {
		return err
	}
	if !resp.GetSuccess() {
		return ErrPhoneRejected
	}
	return nil
}

func (m *Manager) StartConversation(ctx context.Context, numbers []string, groupName string) (string, error) {
	c := m.cli()
	if c == nil || !m.connected() {
		return "", ErrNotConnected
	}
	if len(numbers) == 0 {
		return "", errors.New("no phone numbers given")
	}
	req := &gmproto.GetOrCreateConversationRequest{}
	if groupName != "" {
		req.RCSGroupName = &groupName
	}
	for _, n := range numbers {
		req.Numbers = append(req.Numbers, &gmproto.ContactNumber{MysteriousInt: 2, Number: n, Number2: n})
	}
	resp, err := c.GetOrCreateConversation(ctx, req)
	if err != nil {
		return "", err
	}
	if resp.GetStatus() == gmproto.GetOrCreateConversationResponse_CREATE_RCS {
		// The phone wants explicit confirmation to create an RCS group (same
		// second request the bridge sends).
		if req.RCSGroupName == nil {
			empty := ""
			req.RCSGroupName = &empty
		}
		yes := true
		req.CreateRCSGroup = &yes
		if resp, err = c.GetOrCreateConversation(ctx, req); err != nil {
			return "", err
		}
	}
	conv := resp.GetConversation()
	if conv.GetConversationID() == "" {
		return "", errors.New("your phone returned no conversation")
	}
	m.storeConversation(ctx, conv)
	return conv.GetConversationID(), nil
}

// ---- media ----------------------------------------------------------------

func (m *Manager) mediaPath(msgID string, index int, thumb bool) string {
	h := sha256.Sum256([]byte(fmt.Sprintf("%s|%d|%v", msgID, index, thumb)))
	return filepath.Join(m.dataDir, "media", hex.EncodeToString(h[:]))
}

// WriteMediaCache stores attachment bytes as if downloaded.
func (m *Manager) WriteMediaCache(msgID string, index int, thumb bool, mime string, data []byte) error {
	p := m.mediaPath(msgID, index, thumb)
	if err := os.MkdirAll(filepath.Dir(p), 0o700); err != nil {
		return err
	}
	if err := os.WriteFile(p+".mime", []byte(mime), 0o600); err != nil {
		return err
	}
	tmp := p + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, p)
}

var ErrNoMedia = errors.New("no such attachment")

// ErrPreviewOnly: Google has only a preview of this attachment (typical for
// photos sent from this account), not the full file.
var ErrPreviewOnly = fmt.Errorf("%w: Google only has a preview of this attachment", ErrNoMedia)

// adoptSentMedia gives the real message the bytes we uploaded when it was
// still pending: the phone's echo of a sent photo usually carries only a
// thumbnail, so this is the only full-quality copy (and it saves a download).
func (m *Manager) adoptSentMedia(tmpID, msgID string) {
	if tmpID == "" || strings.HasPrefix(msgID, "tmp:") {
		return
	}
	src := m.mediaPath("tmp:"+tmpID, 0, false)
	dst := m.mediaPath(msgID, 0, false)
	if _, err := os.Stat(src); err != nil {
		return
	}
	if _, err := os.Stat(dst); err == nil {
		return
	}
	data, err := os.ReadFile(src)
	if err != nil {
		m.log.Err(err).Msg("Failed to read sent media")
		return
	}
	mime, _ := os.ReadFile(src + ".mime")
	if err := m.WriteMediaCache(msgID, 0, false, string(mime), data); err != nil {
		m.log.Err(err).Msg("Failed to keep sent media")
	}
}

// sniffMime prefers what the bytes actually are (Google sometimes labels a
// JPEG preview with the original's PNG type).
func sniffMime(data []byte, declared string) string {
	if got := http.DetectContentType(data); strings.HasPrefix(got, "image/") || strings.HasPrefix(got, "video/") || strings.HasPrefix(got, "audio/") {
		return got
	}
	return declared
}

// Media returns attachment bytes, from cache or downloaded via Google.
func (m *Manager) Media(ctx context.Context, msgID string, index int, thumb bool) ([]byte, string, error) {
	p := m.mediaPath(msgID, index, thumb)
	if data, err := os.ReadFile(p); err == nil {
		mime, _ := os.ReadFile(p + ".mime")
		return data, string(mime), nil
	}
	_, raw, err := m.store.GetMessage(ctx, msgID)
	if errors.Is(err, store.ErrNotFound) || len(raw) == 0 {
		return nil, "", ErrNoMedia
	} else if err != nil {
		return nil, "", err
	}
	var msg gmproto.Message
	if err := proto.Unmarshal(raw, &msg); err != nil {
		return nil, "", fmt.Errorf("decode stored message: %w", err)
	}
	infos := msg.GetMessageInfo()
	if index < 0 || index >= len(infos) || infos[index].GetMediaContent() == nil {
		return nil, "", ErrNoMedia
	}
	mc := infos[index].GetMediaContent()
	mime := mc.GetMimeType()
	var data []byte
	// Same order as mautrix-gmessages: the real file, else the thumbnail,
	// and the tiny inline preview only when there is nothing else.
	switch {
	case thumb && mc.GetThumbnailMediaID() != "":
		data, err = m.download(ctx, mc.GetThumbnailMediaID(), mc.GetThumbnailDecryptionKey())
	case thumb && len(mc.GetMediaData()) > 0:
		data = mc.GetMediaData()
	case thumb:
		return nil, "", ErrNoMedia
	case mc.GetMediaID() != "":
		data, err = m.download(ctx, mc.GetMediaID(), mc.GetDecryptionKey())
	case mc.GetThumbnailMediaID() != "" || len(mc.GetMediaData()) > 0:
		// Don't pass a preview off as the full file; clients show the thumbnail.
		return nil, "", ErrPreviewOnly
	default:
		return nil, "", ErrNoMedia
	}
	if err != nil {
		return nil, "", err
	}
	mime = sniffMime(data, mime)
	if err := m.WriteMediaCache(msgID, index, thumb, mime, data); err != nil {
		m.log.Err(err).Msg("Failed to cache media")
	}
	return data, mime, nil
}

func (m *Manager) download(ctx context.Context, mediaID string, key []byte) ([]byte, error) {
	c := m.cli()
	if c == nil {
		return nil, ErrNotConnected
	}
	r, err := c.DownloadMedia(ctx, mediaID, key)
	if err != nil {
		return nil, fmt.Errorf("download from Google: %w", err)
	}
	defer r.Close()
	return io.ReadAll(io.LimitReader(r, 200<<20))
}

// Avatar photos come from the phone (through Google), so they're cached on
// the hub for a long time and fetched in small paced batches: requests that
// arrive within avatarBatchWindow share one phone request, and batches go out
// at most every avatarBatchGap. A request whose caller gives up (row scrolled
// away) is dropped before it reaches Google.
const (
	avatarFresh       = 30 * 24 * time.Hour
	avatarNoneFresh   = 7 * 24 * time.Hour
	avatarBatchWindow = 1500 * time.Millisecond
	avatarBatchGap    = 5 * time.Second
	avatarBatchMax    = 25
)

type avatarReq struct {
	ctx context.Context
	id  string
	ch  chan error
}

func (m *Manager) avatarPath(participantID string) string {
	h := sha256.Sum256([]byte(participantID))
	return filepath.Join(m.dataDir, "avatars", hex.EncodeToString(h[:]))
}

func (m *Manager) Avatar(ctx context.Context, participantID string) ([]byte, error) {
	p := m.avatarPath(participantID)
	fresh := func() ([]byte, error, bool) {
		if st, err := os.Stat(p); err == nil && time.Since(st.ModTime()) < avatarFresh {
			data, err := os.ReadFile(p)
			return data, err, true
		}
		if st, err := os.Stat(p + ".none"); err == nil && time.Since(st.ModTime()) < avatarNoneFresh {
			return nil, ErrNoMedia, true
		}
		return nil, nil, false
	}
	if data, err, ok := fresh(); ok {
		return data, err
	}
	if !m.connected() {
		if data, err := os.ReadFile(p); err == nil {
			return data, nil // stale beats nothing while offline; refreshed once connected
		}
		return nil, ErrNotConnected
	}
	req := avatarReq{ctx: ctx, id: participantID, ch: make(chan error, 1)}
	select {
	case m.avatarQ <- req:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	select {
	case err := <-req.ch:
		if err != nil {
			return nil, err
		}
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	if data, err, ok := fresh(); ok {
		return data, err
	}
	return nil, ErrNoMedia
}

func (m *Manager) avatarLoop(ctx context.Context) {
	var last time.Time
	for {
		var first avatarReq
		select {
		case <-ctx.Done():
			return
		case first = <-m.avatarQ:
		}
		batch := []avatarReq{first}
		window := time.After(avatarBatchWindow)
	collect:
		for len(batch) < avatarBatchMax*2 {
			select {
			case r := <-m.avatarQ:
				batch = append(batch, r)
			case <-window:
				break collect
			case <-ctx.Done():
				return
			}
		}
		if d := avatarBatchGap - time.Since(last); d > 0 {
			select {
			case <-ctx.Done():
				return
			case <-time.After(d):
			}
		}
		// Drop callers that gave up and duplicates; cap the batch size and
		// put the overflow back in line for the next round.
		waiting := map[string][]avatarReq{}
		var ids []string
		var overflow []avatarReq
		for _, r := range batch {
			if r.ctx.Err() != nil {
				continue
			}
			if _, ok := waiting[r.id]; !ok {
				if len(ids) >= avatarBatchMax {
					overflow = append(overflow, r)
					continue
				}
				ids = append(ids, r.id)
			}
			waiting[r.id] = append(waiting[r.id], r)
		}
		for _, r := range overflow {
			go func(r avatarReq) {
				select {
				case m.avatarQ <- r:
				case <-r.ctx.Done():
				}
			}(r)
		}
		if len(ids) == 0 {
			continue
		}
		err := m.fetchAvatars(ctx, ids)
		last = time.Now()
		for _, rs := range waiting {
			for _, r := range rs {
				r.ch <- err
			}
		}
	}
}

func (m *Manager) fetchAvatars(ctx context.Context, ids []string) error {
	c := m.cli()
	if c == nil || !m.connected() {
		return ErrNotConnected
	}
	rctx, cancel := context.WithTimeout(ctx, time.Minute)
	defer cancel()
	resp, err := c.GetParticipantThumbnail(rctx, ids...)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Join(m.dataDir, "avatars"), 0o700); err != nil {
		return err
	}
	got := map[string][]byte{}
	for _, t := range resp.GetThumbnail() {
		if b := t.GetData().GetImageBuffer(); len(b) > 0 {
			got[t.GetIdentifier()] = b
		}
	}
	m.log.Debug().Int("requested", len(ids)).Int("photos", len(got)).Msg("Fetched avatar batch")
	for _, id := range ids {
		p := m.avatarPath(id)
		if data, ok := got[id]; ok {
			if err := os.WriteFile(p, data, 0o600); err != nil {
				return err
			}
			_ = os.Remove(p + ".none")
		} else {
			if err := os.WriteFile(p+".none", nil, 0o600); err != nil {
				return err
			}
		}
	}
	return nil
}
