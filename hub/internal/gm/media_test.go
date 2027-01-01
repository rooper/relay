package gm

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/rs/zerolog"
	"google.golang.org/protobuf/proto"

	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"

	"relay/hub/internal/store"
)

func mediaManager(t *testing.T) (*Manager, *store.Store) {
	t.Helper()
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	return New(context.Background(), st, t.TempDir(), zerolog.Nop()), st
}

func putMediaMessage(t *testing.T, st *store.Store, id string, mc *gmproto.MediaContent) {
	t.Helper()
	raw, err := proto.Marshal(&gmproto.Message{MessageID: id, ConversationID: "c",
		MessageInfo: []*gmproto.MessageInfo{{Data: &gmproto.MessageInfo_MediaContent{MediaContent: mc}}}})
	if err != nil {
		t.Fatal(err)
	}
	m := &store.Message{ID: id, ConversationID: "c", TS: 1, Status: "delivered",
		Attachments: []store.Attachment{{Index: 0, Kind: "image"}}, Reactions: []store.Reaction{}}
	if _, err := st.UpsertMessage(context.Background(), m, raw); err != nil {
		t.Fatal(err)
	}
}

// A sent photo's echo has only a thumbnail and a tiny inline preview. The
// full-size request must not return that preview (it rendered as a blurry
// postage stamp); the thumbnail request may use the inline bytes.
func TestMediaDoesNotPassPreviewOffAsFull(t *testing.T) {
	m, st := mediaManager(t)
	ctx := context.Background()
	jpeg := []byte("\xff\xd8\xff\xe0\x00\x10JFIF\x00tiny")
	putMediaMessage(t, st, "42", &gmproto.MediaContent{MimeType: "image/png", ThumbnailMediaID: "t1", MediaData: jpeg})
	if _, _, err := m.Media(ctx, "42", 0, false); !errors.Is(err, ErrPreviewOnly) || !errors.Is(err, ErrNoMedia) {
		t.Fatalf("full with only a preview: got %v", err)
	}
	putMediaMessage(t, st, "43", &gmproto.MediaContent{MimeType: "image/png", MediaData: jpeg})
	data, mime, err := m.Media(ctx, "43", 0, true)
	if err != nil || string(data) != string(jpeg) {
		t.Fatalf("thumb from inline data: %v %q", err, data)
	}
	if mime != "image/jpeg" {
		t.Fatalf("mime should come from the bytes, got %q", mime)
	}
}

func TestSentMediaIsAdoptedByEcho(t *testing.T) {
	m, st := mediaManager(t)
	ctx := context.Background()
	orig := []byte("\x89PNG\r\n\x1a\n original bytes")
	if err := m.WriteMediaCache("tmp:abc", 0, false, "image/png", orig); err != nil {
		t.Fatal(err)
	}
	putMediaMessage(t, st, "44", &gmproto.MediaContent{MimeType: "image/png", ThumbnailMediaID: "t1"})
	m.adoptSentMedia("abc", "44")
	data, mime, err := m.Media(ctx, "44", 0, false)
	if err != nil || string(data) != string(orig) || mime != "image/png" {
		t.Fatalf("echo should serve the uploaded original: %v %q %q", err, mime, data)
	}
	m.adoptSentMedia("", "45")       // no tmp id: nothing to do
	m.adoptSentMedia("abc", "tmp:x") // never onto another pending row
}

// A send nobody confirms must end up visibly failed, not "sending" forever.
func TestStalePendingSendsFail(t *testing.T) {
	m, st := mediaManager(t)
	ctx := context.Background()
	put := func(id string, age time.Duration, text string) {
		p := &store.Message{ID: id, ConversationID: "c", TS: time.Now().Add(-age).UnixMicro(), Status: "sending",
			StatusText: text, TmpID: strings.TrimPrefix(id, "tmp:"), Attachments: []store.Attachment{}, Reactions: []store.Reaction{}}
		if _, err := st.UpsertMessage(ctx, p, nil); err != nil {
			t.Fatal(err)
		}
	}
	put("tmp:old", 11*time.Minute, "")
	put("tmp:fresh", time.Minute, "")
	put("tmp:waiting", 3*time.Minute, statusWaitingForPhone) // phone not back (not connected in tests): keep waiting
	m.expireStalePending(ctx)
	status := func(id string) string {
		msg, _, err := st.GetMessage(ctx, id)
		if err != nil {
			t.Fatal(err)
		}
		return msg.Status
	}
	if s := status("tmp:old"); s != "failed" {
		t.Errorf("11-minute-old send: %s", s)
	}
	if s := status("tmp:fresh"); s != "sending" {
		t.Errorf("1-minute-old send: %s", s)
	}
	if s := status("tmp:waiting"); s != "sending" {
		t.Errorf("waiting for an offline phone: %s", s)
	}
	if err := m.RetrySend(ctx, "42"); !errors.Is(err, store.ErrNotFound) && !errors.Is(err, ErrNotRetryable) {
		t.Errorf("retry of a non-pending message: %v", err)
	}
}

// The full file's download id can arrive in an update that changes nothing a
// client sees. The hub has to keep it, or the file stays "preview only".
func TestMediaKeepsLaterDownloadID(t *testing.T) {
	m, st := mediaManager(t)
	putMediaMessage(t, st, "42", &gmproto.MediaContent{MimeType: "image/png", ThumbnailMediaID: "t1"})
	putMediaMessage(t, st, "42", &gmproto.MediaContent{MimeType: "image/png", ThumbnailMediaID: "t1", MediaID: "full"})
	// Without a Google connection, asking for the download is as far as it gets.
	if _, _, err := m.Media(context.Background(), "42", 0, false); !errors.Is(err, ErrNotConnected) {
		t.Fatalf("got %v, want a download attempt", err)
	}
}
