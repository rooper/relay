package main

import (
	"bytes"
	"context"
	"flag"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"os"
	"strings"
	"time"

	"relay/hub/internal/gm"
	"relay/hub/internal/store"
)

// seed fills a data dir with clearly fake conversations for developing the
// Mac app without a phone. Never run against the real hub data dir.
func seed(args []string) {
	fs := flag.NewFlagSet("seed", flag.ExitOnError)
	dataDir := fs.String("data", "./devdata", "data directory to fill")
	filler := fs.Int("filler", 0, "extra fake conversations (20 messages each) for testing at a real inbox's scale")
	fuzz := fs.Bool("fuzz", false, "add pathological conversations: 50-person group, 200 reactions, huge images, reply chains, "+
		"5,000-char / 2,000-char URL / emoji / RTL / CJK / ZWJ texts, a 10,000-message thread (c8 is always seeded)")
	fs.Parse(args)
	log := newLogger(false)
	if err := os.MkdirAll(*dataDir, 0o700); err != nil {
		log.Fatal().Err(err).Msg("mkdir")
	}
	st, err := store.Open(*dataDir)
	if err != nil {
		log.Fatal().Err(err).Msg("open")
	}
	defer st.Close()
	if seq, _ := st.CurrentSeq(context.Background()); seq > 0 {
		log.Fatal().Msg("data dir already has data; seed only into an empty dir")
	}
	ctx := context.Background()
	mgr := gm.New(ctx, st, *dataDir, log)
	now := time.Now()
	us := func(t time.Time) int64 { return t.UnixMicro() }
	me := store.Participant{ID: "1", Name: "Me", IsMe: true, Number: "+15550000000"}

	type person struct{ id, name, first, number, color string }
	people := []person{
		{"11", "Avery Test", "Avery", "+15550100001", "#ef6c00"},
		{"12", "Blake Sample", "Blake", "+15550100002", "#1e88e5"},
		{"13", "Casey Demo", "Casey", "+15550100003", "#8e24aa"},
		{"14", "Drew Placeholder", "Drew", "+15550100004", "#43a047"},
		{"15", "", "", "+15550100005", "#757575"},
	}
	part := func(p person) store.Participant {
		return store.Participant{ID: p.id, Name: p.name, FirstName: p.first, Number: p.number,
			FormattedNumber: p.number, AvatarColor: p.color}
	}

	n := 0
	msgID := func() string { n++; return fmt.Sprintf("m%04d", n) }
	put := func(m *store.Message) {
		if m.Attachments == nil {
			m.Attachments = []store.Attachment{}
		}
		if m.Reactions == nil {
			m.Reactions = []store.Reaction{}
		}
		if _, err := st.UpsertMessage(ctx, m, nil); err != nil {
			log.Fatal().Err(err).Msg("message")
		}
	}
	conv := func(c *store.Conversation) {
		if err := st.UpsertConversation(ctx, c, nil); err != nil {
			log.Fatal().Err(err).Msg("conversation")
		}
		if err := st.SetBackfill(ctx, c.ID, "", true); err != nil {
			log.Fatal().Err(err).Msg("backfill")
		}
	}

	// 1. RCS DM with a long history, reactions, a reply, an image.
	lines := []string{
		"hey are you around this weekend?", "yeah mostly, what's up", "thinking about a hike saturday",
		"which trail", "the one by the lake, ~6 miles", "I'm in. what time", "8am at the trailhead?",
		"perfect", "bring the good snacks", "always 😎", "also did you ever fix the bike",
		"new chain, rides great now", "nice", "ok see you saturday",
	}
	t := now.Add(-3 * 24 * time.Hour)
	var lastID string
	for i, l := range lines {
		fromMe := i%2 == 1
		m := &store.Message{ID: msgID(), ConversationID: "c1", FromMe: fromMe, TS: us(t), Protocol: "rcs", Text: l}
		if fromMe {
			m.SenderID, m.Status = "1", "read"
		} else {
			m.SenderID, m.SenderName, m.Status = "11", "Avery Test", "received"
		}
		if i == 9 {
			m.Reactions = []store.Reaction{{Emoji: "😂", ParticipantIDs: []string{"11"}}}
		}
		if i == 6 {
			m.Reactions = []store.Reaction{{Emoji: "👍", ParticipantIDs: []string{"1"}, FromMe: true}}
		}
		put(m)
		lastID = m.ID
		t = t.Add(time.Duration(7+i*3) * time.Minute)
		if i == 7 {
			t = now.Add(-2 * time.Hour)
		}
	}
	img := &store.Message{ID: msgID(), ConversationID: "c1", SenderID: "11", SenderName: "Avery Test",
		TS: us(now.Add(-90 * time.Minute)), Protocol: "rcs", Status: "received",
		Attachments: []store.Attachment{{Index: 0, Kind: "image", Mime: "image/png", Name: "trail.png", Width: 640, Height: 480, HasThumbnail: true}}}
	put(img)
	pngBytes := fakePNG(640, 480)
	_ = mgr.WriteMediaCache(img.ID, 0, false, "image/png", pngBytes)
	_ = mgr.WriteMediaCache(img.ID, 0, true, "image/png", fakePNG(160, 120))
	reply := &store.Message{ID: msgID(), ConversationID: "c1", SenderID: "1", FromMe: true,
		TS: us(now.Add(-80 * time.Minute)), Protocol: "rcs", Status: "delivered", Text: "that view though", ReplyToID: img.ID}
	put(reply)
	_ = lastID
	conv(&store.Conversation{ID: "c1", Name: "Avery Test", Protocol: "rcs", Status: "active", Unread: false, Pinned: true,
		LastTS: reply.TS, Snippet: reply.Text, SnippetFromMe: true, AvatarColor: "#ef6c00",
		Participants: []store.Participant{me, part(people[0])}})

	// 2. SMS DM with a failed outgoing message, unread.
	t = now.Add(-26 * time.Hour)
	sms := []struct {
		me   bool
		text string
	}{{false, "Your table is ready in 10 min"}, {true, "Thanks, on our way"}, {false, "Running late? We can hold 15 min"}}
	for _, s := range sms {
		m := &store.Message{ID: msgID(), ConversationID: "c2", FromMe: s.me, TS: us(t), Protocol: "sms", Text: s.text}
		if s.me {
			m.SenderID, m.Status = "1", "sent"
		} else {
			m.SenderID, m.SenderName, m.Status = "12", "Blake Sample", "received"
		}
		put(m)
		t = t.Add(4 * time.Minute)
	}
	failed := &store.Message{ID: store.PendingID("seed-failed"), ConversationID: "c2", SenderID: "1", FromMe: true,
		TS: us(t), Protocol: "sms", Status: "failed", StatusText: "Your phone rejected the message (FAILURE_4)",
		Text: "yes please, 5 min away", TmpID: "seed-failed"}
	put(failed)
	in := &store.Message{ID: msgID(), ConversationID: "c2", SenderID: "12", SenderName: "Blake Sample",
		TS: us(now.Add(-20 * time.Minute)), Protocol: "sms", Status: "received", Text: "Are you still coming?"}
	put(in)
	conv(&store.Conversation{ID: "c2", Name: "Blake Sample", Protocol: "sms", Status: "active", Unread: true,
		LastTS: in.TS, Snippet: in.Text, SnippetSender: "Blake Sample", AvatarColor: "#1e88e5",
		Participants: []store.Participant{me, part(people[1])}})

	// 3. Group chat (RCS) with info rows and sender names.
	t = now.Add(-5 * time.Hour)
	put(&store.Message{ID: msgID(), ConversationID: "c3", TS: us(t), Protocol: "rcs", Status: "info", Text: "Drew Placeholder joined the conversation"})
	group := []struct{ who, text string }{
		{"13", "who's bringing what for friday"}, {"14", "I've got drinks"}, {"1", "I'll do the grill stuff"},
		{"13", "amazing. dessert?"}, {"14", "casey you're on dessert"}, {"13", "fine 🙄🍰"},
	}
	var lastGroup *store.Message
	for _, g := range group {
		t = t.Add(3 * time.Minute)
		m := &store.Message{ID: msgID(), ConversationID: "c3", SenderID: g.who, TS: us(t), Protocol: "rcs", Text: g.text, Status: "received"}
		switch g.who {
		case "1":
			m.FromMe, m.Status = true, "read"
		case "13":
			m.SenderName = "Casey Demo"
		case "14":
			m.SenderName = "Drew Placeholder"
		}
		put(m)
		lastGroup = m
	}
	lastGroup.Reactions = []store.Reaction{{Emoji: "❤️", ParticipantIDs: []string{"1", "14"}, FromMe: true}}
	put(lastGroup)
	conv(&store.Conversation{ID: "c3", Name: "Friday BBQ", IsGroup: true, Protocol: "rcs", Status: "active", Unread: true,
		LastTS: lastGroup.TS, Snippet: lastGroup.Text, SnippetSender: "Casey", AvatarColor: "#8e24aa",
		Participants: []store.Participant{me, part(people[2]), part(people[3])}})

	// 4. Unknown number, short code style.
	code := &store.Message{ID: msgID(), ConversationID: "c4", SenderID: "15", TS: us(now.Add(-6 * 24 * time.Hour)),
		Protocol: "sms", Status: "received", Text: "Your verification code is 000000. It expires in 10 minutes."}
	put(code)
	conv(&store.Conversation{ID: "c4", Name: "+15550100005", Protocol: "sms", Status: "active",
		LastTS: code.TS, Snippet: code.Text, AvatarColor: "#757575", Participants: []store.Participant{me, part(people[4])}})

	// 5. Archived conversation.
	old := &store.Message{ID: msgID(), ConversationID: "c5", SenderID: "1", FromMe: true, TS: us(now.Add(-60 * 24 * time.Hour)),
		Protocol: "rcs", Status: "read", Text: "thanks again for the ride!"}
	put(old)
	conv(&store.Conversation{ID: "c5", Name: "Drew Placeholder", Protocol: "rcs", Status: "archived",
		LastTS: old.TS, Snippet: old.Text, SnippetFromMe: true, AvatarColor: "#43a047",
		Participants: []store.Participant{me, part(people[3])}})

	// 6. Bulk history so search and scrolling have something to chew on.
	t = now.Add(-400 * 24 * time.Hour)
	words := []string{"lake", "pizza", "tuesday", "invoice", "dog", "airport", "concert", "tickets", "rain", "garage"}
	var bulkLast *store.Message
	for i := 0; i < 1500; i++ {
		t = t.Add(time.Duration(3+i%17) * time.Hour)
		fromMe := i%3 == 0
		m := &store.Message{ID: msgID(), ConversationID: "c6", TS: us(t), Protocol: "rcs",
			Text: fmt.Sprintf("message %d about the %s and the %s", i, words[i%len(words)], words[(i*7)%len(words)])}
		if fromMe {
			m.SenderID, m.FromMe, m.Status = "1", true, "read"
		} else {
			m.SenderID, m.SenderName, m.Status = "13", "Casey Demo", "received"
		}
		put(m)
		bulkLast = m
	}
	conv(&store.Conversation{ID: "c6", Name: "Casey Demo", Protocol: "rcs", Status: "active",
		LastTS: bulkLast.TS, Snippet: bulkLast.Text, AvatarColor: "#8e24aa",
		Participants: []store.Participant{me, part(people[2])}})

	// 7. Messages the phone hasn't downloaded (MMS placeholders).
	{
		p := person{"16", "Gray Pending", "Gray", "+15550100006", "#6d4c41"}
		var last *store.Message
		for _, s := range []struct {
			ago          time.Duration
			status, text string
		}{
			{5 * 24 * time.Hour, "pending_download", "Waiting for your phone to download this message"},
			{3 * time.Hour, "download_failed", "Your phone couldn't download this message: it's too large"},
			{2 * time.Hour, "pending_download", "Auto-download is off for this message. Download it in Messages on your phone."},
			{20 * time.Minute, "pending_download", "Your phone is downloading this message"},
		} {
			m := &store.Message{ID: msgID(), ConversationID: "c7", TS: us(now.Add(-s.ago)), Protocol: "mms",
				SenderID: p.id, SenderName: p.name, Status: s.status, StatusText: s.text}
			put(m)
			last = m
		}
		conv(&store.Conversation{ID: "c7", Name: p.name, Protocol: "sms", Status: "active", LastTS: last.TS,
			AvatarColor: p.color, Participants: []store.Participant{me, part(p)}})
	}

	// 8. Big SMS group, 13 messages, reactions, one very long message (shape of a
	// chat that sent the thread view into a layout loop on 2026-11-13).
	{
		parts := []store.Participant{me}
		for i := 0; i < 14; i++ {
			parts = append(parts, store.Participant{ID: fmt.Sprintf("8%02d", i), Name: fmt.Sprintf("Group Member %d", i), FirstName: "Member",
				Number: fmt.Sprintf("+1555%07d", 3000000+i), FormattedNumber: fmt.Sprintf("+1555%07d", 3000000+i), AvatarColor: "#5e35b1"})
		}
		long := strings.Repeat("This is a long announcement to the whole group with details about the plan. ", 12)[:885]
		var last *store.Message
		for j := 0; j < 13; j++ {
			sender := parts[1+(j*5)%14]
			m := &store.Message{ID: msgID(), ConversationID: "c8", TS: us(now.Add(-time.Duration(13-j) * 9 * time.Minute)), Protocol: "mms",
				SenderID: sender.ID, Status: "received", Text: fmt.Sprintf("group message %d", j)}
			if j == 4 {
				m.Text = long
			}
			if j%4 == 1 {
				m.SenderID, m.FromMe, m.Status = "1", true, "delivered"
			}
			if j == 2 || j == 4 || j == 7 || j == 11 {
				m.Reactions = []store.Reaction{{Emoji: "👍", ParticipantIDs: []string{"801", "1"}, FromMe: j == 4}, {Emoji: "😂", ParticipantIDs: []string{"805"}}}
			}
			put(m)
			last = m
		}
		conv(&store.Conversation{ID: "c8", Name: "Group Member 0, Group Member 1", IsGroup: true, Protocol: "sms", Status: "active",
			LastTS: last.TS, Snippet: last.Text, AvatarColor: "#5e35b1", Participants: parts})
	}

	// Filler at a real inbox's scale (performance testing without real data).
	emoji := []string{"", "😂", "❤️ see you then", "", "👍👍", "🎉 congrats!!", "", "🙏"}
	for i := 0; i < *filler; i++ {
		id := fmt.Sprintf("f%04d", i)
		pid := fmt.Sprintf("9%04d", i)
		fp := store.Participant{ID: pid, Name: fmt.Sprintf("Filler Person %d", i), FirstName: "Filler",
			Number: fmt.Sprintf("+1555%07d", 2000000+i), FormattedNumber: fmt.Sprintf("+1555%07d", 2000000+i),
			AvatarColor: []string{"#ef6c00", "#1e88e5", "#8e24aa", "#43a047"}[i%4]}
		parts := []store.Participant{me, fp}
		group := i%9 == 0
		if group {
			parts = append(parts, part(people[i%4]))
		}
		t0 := now.Add(-time.Duration(i) * 5 * time.Hour)
		var last *store.Message
		for j := 0; j < 20; j++ {
			m := &store.Message{ID: msgID(), ConversationID: id, TS: us(t0.Add(-time.Duration(20-j) * 7 * time.Minute)), Protocol: "rcs",
				Text: fmt.Sprintf("filler %d line %d %s", i, j, emoji[(i+j)%len(emoji)])}
			if j%2 == 0 {
				m.SenderID, m.FromMe, m.Status = "1", true, "read"
			} else {
				m.SenderID, m.SenderName, m.Status = pid, fp.Name, "received"
			}
			put(m)
			last = m
		}
		conv(&store.Conversation{ID: id, Name: fp.Name, IsGroup: group, Protocol: "rcs", Status: "active",
			Unread: i%7 == 0, LastTS: last.TS, Snippet: last.Text, SnippetFromMe: last.FromMe,
			AvatarColor: fp.AvatarColor, Participants: parts})
	}

	if *fuzz {
		seedFuzz(now, me, msgID, put, conv)
	}

	// Address book: the people above plus a few never messaged.
	contacts := []gm.Contact{}
	for _, p := range append(people, person{"21", "Emerson Example", "Emerson", "+15550100021", "#00897b"},
		person{"22", "Finley Fixture", "Finley", "+15550100022", "#c62828"},
		person{"23", "Avery Second", "Avery", "+15550100023", "#5e35b1"}) {
		if p.name == "" {
			continue
		}
		contacts = append(contacts, gm.Contact{ID: p.id, ContactID: "k" + p.id, Name: p.name, Number: p.number,
			FormattedNumber: p.number, AvatarColor: p.color})
	}
	if err := mgr.SaveContacts(ctx, contacts, now); err != nil {
		log.Fatal().Err(err).Msg("contacts")
	}
	seq, _ := st.CurrentSeq(ctx)
	log.Info().Int64("seq", seq).Str("data", *dataDir).Msg("Seeded fake data")
}

func fakePNG(w, h int) []byte {
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			sky := y < h*3/5
			c := color.RGBA{uint8(60 + y*100/h), uint8(120 + y*80/h), 200, 255}
			if !sky {
				c = color.RGBA{40, uint8(90 + (x*60)/w), 50, 255}
			}
			img.Set(x, y, c)
		}
	}
	var buf bytes.Buffer
	_ = png.Encode(&buf, img)
	return buf.Bytes()
}

// seedFuzz adds conversations shaped to break layout and performance (the
// Mac lab's Synthetic.fuzz has the same shapes, ids prefixed "x-").
func seedFuzz(now time.Time, me store.Participant, msgID func() string, put func(*store.Message), conv func(*store.Conversation)) {
	us := func(t time.Time) int64 { return t.UnixMicro() }
	person := func(prefix string, i int, color string) store.Participant {
		n := fmt.Sprintf("+1555%07d", 4000000+len(prefix)*100000+i)
		return store.Participant{ID: fmt.Sprintf("%s%03d", prefix, i), Name: fmt.Sprintf("Fuzz %s %d", strings.ToUpper(prefix), i),
			FirstName: "Fuzz", Number: n, FormattedNumber: n, AvatarColor: color}
	}
	finish := func(c *store.Conversation, last *store.Message) {
		c.LastTS, c.Snippet, c.SnippetFromMe = last.TS, last.Text, last.FromMe
		if !last.FromMe {
			c.SnippetSender = last.SenderName
		}
		conv(c)
	}

	// 50 other people: a very long generated title and many senders.
	{
		parts := []store.Participant{me}
		for i := 0; i < 50; i++ {
			parts = append(parts, person("g", i, []string{"#ef6c00", "#1e88e5", "#8e24aa", "#43a047"}[i%4]))
		}
		start := now.Add(-30 * time.Minute).Add(-120 * 70 * time.Second)
		var last *store.Message
		for j := 0; j < 120; j++ {
			s := parts[1+(j*13)%50]
			m := &store.Message{ID: msgID(), ConversationID: "x-group50", SenderID: s.ID, SenderName: s.Name, Status: "received",
				TS: us(start.Add(time.Duration(j) * 70 * time.Second)), Protocol: "rcs", Text: fmt.Sprintf("group of fifty, message %d", j)}
			if j%7 == 3 {
				m.SenderID, m.SenderName, m.FromMe, m.Status = "1", "", true, "read"
			}
			put(m)
			last = m
		}
		finish(&store.Conversation{ID: "x-group50", IsGroup: true, Protocol: "rcs", Status: "active", AvatarColor: "#00897b",
			Participants: parts}, last)
	}

	// 200 different reactions on one message; one reaction from 200 people on another.
	{
		parts := []store.Participant{me}
		for i := 0; i < 60; i++ {
			parts = append(parts, person("r", i, "#c62828"))
		}
		distinct := []store.Reaction{}
		for i := 0; i < 200; i++ {
			distinct = append(distinct, store.Reaction{Emoji: string(rune(0x1F400 + i)), ParticipantIDs: []string{parts[1+i%60].ID}, FromMe: i == 7})
		}
		ids := []string{}
		for i := 0; i < 200; i++ {
			if i < 60 {
				ids = append(ids, parts[1+i].ID)
			} else {
				ids = append(ids, fmt.Sprintf("gone%d", i))
			}
		}
		crowd := []store.Reaction{{Emoji: "❤️", ParticipantIDs: ids}}
		var last *store.Message
		for j := 0; j < 20; j++ {
			s := parts[1+j%60]
			m := &store.Message{ID: msgID(), ConversationID: "x-reactions200", SenderID: s.ID, SenderName: s.Name, Status: "received",
				TS: us(now.Add(-time.Hour).Add(time.Duration(j) * time.Minute)), Protocol: "rcs", Text: fmt.Sprintf("reaction test %d", j)}
			switch j {
			case 5:
				m.Reactions = distinct
			case 12:
				m.Reactions = crowd
			case 19:
				m.Reactions = append(append([]store.Reaction{}, distinct...), crowd...)
			}
			put(m)
			last = m
		}
		finish(&store.Conversation{ID: "x-reactions200", Name: "Reactions 200", IsGroup: true, Protocol: "rcs", Status: "active",
			AvatarColor: "#c62828", Participants: parts}, last)
	}

	// Huge and odd image dimensions, a 500-character file name, all of them in one message.
	{
		p := store.Participant{ID: "x-img", Name: "Huge Images", Number: "+15550199001", FormattedNumber: "+15550199001", AvatarColor: "#ef6c00"}
		shapes := []store.Attachment{
			{Kind: "image", Mime: "image/png", Name: "square.png", Size: 900000000, Width: 30000, Height: 30000, HasThumbnail: true},
			{Kind: "image", Mime: "image/jpeg", Name: "panorama.jpg", Size: 40000000, Width: 20000, Height: 200, HasThumbnail: true},
			{Kind: "image", Mime: "image/jpeg", Name: "tall.jpg", Size: 40000000, Width: 200, Height: 20000, HasThumbnail: true},
			{Kind: "image", Mime: "image/jpeg"},
			{Kind: "image", Mime: "image/gif", Name: "pixel.gif", Size: 43, Width: 1, Height: 1, HasThumbnail: true},
			{Kind: "video", Mime: "video/mp4", Name: "wide.mp4", Size: 2000000000, Width: 16000, Height: 9000, HasThumbnail: true},
			{Kind: "file", Mime: "application/pdf", Name: strings.Repeat("very long file name ", 25) + ".pdf", Size: 1},
		}
		base := now.Add(-2 * time.Hour)
		var last *store.Message
		for j, a := range shapes {
			m := &store.Message{ID: msgID(), ConversationID: "x-huge-images", SenderID: p.ID, SenderName: p.Name, Status: "received",
				TS: us(base.Add(time.Duration(j) * time.Minute)), Protocol: "rcs", Attachments: []store.Attachment{a}}
			put(m)
			last = m
		}
		all := []store.Attachment{}
		for i, a := range shapes {
			a.Index = i
			all = append(all, a)
		}
		m := &store.Message{ID: msgID(), ConversationID: "x-huge-images", SenderID: "1", FromMe: true, Status: "delivered",
			TS: us(base.Add(time.Duration(len(shapes)) * time.Minute)), Protocol: "rcs", Text: "all of them", Attachments: all}
		put(m)
		last = m
		c := &store.Conversation{ID: "x-huge-images", Name: p.Name, Protocol: "rcs", Status: "active", AvatarColor: p.AvatarColor,
			Participants: []store.Participant{me, p}}
		finish(c, last)
	}

	// 300 replies: chains, quotes of messages not in the store, quotes far above any window.
	{
		p := store.Participant{ID: "x-rep", Name: "Reply Chain", Number: "+15550199002", FormattedNumber: "+15550199002", AvatarColor: "#1e88e5"}
		base := now.Add(-3 * time.Hour).Add(-300 * 30 * time.Second)
		ids := []string{}
		var last *store.Message
		for j := 0; j < 300; j++ {
			m := &store.Message{ID: msgID(), ConversationID: "x-replies", SenderID: p.ID, SenderName: p.Name, Status: "received",
				TS: us(base.Add(time.Duration(j) * 30 * time.Second)), Protocol: "rcs", Text: fmt.Sprintf("reply chain message %d", j)}
			if j%2 == 1 {
				m.SenderID, m.SenderName, m.FromMe, m.Status = "1", "", true, "delivered"
			}
			switch {
			case j%5 == 0 && j > 0:
				m.ReplyToID = ids[j-1]
			case j%5 == 1:
				m.ReplyToID = fmt.Sprintf("x-replies-missing-%d", j)
			case j%5 == 2 && j > 250:
				m.ReplyToID = ids[j-250]
			case j%5 == 3 && j > 3:
				m.ReplyToID = ids[j-3]
				m.Text = strings.Repeat("quoted reply ", 40)
			}
			put(m)
			ids = append(ids, m.ID)
			last = m
		}
		finish(&store.Conversation{ID: "x-replies", Name: p.Name, Protocol: "rcs", Status: "active", AvatarColor: p.AvatarColor,
			Participants: []store.Participant{me, p}}, last)
	}

	// Texts: 5,000 characters, a 2,000-character URL, emoji-only, ZWJ, RTL, CJK, combining marks, controls.
	{
		p := store.Participant{ID: "x-txt", Name: "مرحبا 日本語 Ünïcødé", Number: "+15550199003", FormattedNumber: "+15550199003", AvatarColor: "#8e24aa"}
		texts := []string{
			strings.Repeat("Long message with many words that wraps across a great many lines. ", 75),
			"https://example.com/" + strings.Repeat("x", 2000),
			"😂", "❤️👍🎉", "👨‍👩‍👧‍👦", "👍🏽👍🏿", "🇺🇸🇯🇵🇧🇷", "🏳️‍🌈",
			"مرحبا كيف حالك؟ هذا نص عربي طويل لاختبار الاتجاه من اليمين إلى اليسار",
			"これは日本語のテキストです。折り返しのテストをしています。漢字とかなが混在しています。",
			"Z̷̢̛͔̈a̸̡̛͖l̵̨̛͓g̶̢̛͔ơ̷̢͔ text with combining marks",
			"line one\n\n\nline four after blank lines\n",
			"a",
			"Tabs\tand\tcontrol\u0007chars and a zero width\u200bspace",
			strings.Repeat("😂", 400),
			strings.Repeat("W", 3000),
		}
		base := now.Add(-4 * time.Hour)
		var last *store.Message
		for j, t := range texts {
			m := &store.Message{ID: msgID(), ConversationID: "x-texts", SenderID: p.ID, SenderName: p.Name, Status: "received",
				TS: us(base.Add(time.Duration(j) * time.Minute)), Protocol: "rcs", Text: t}
			if j%3 == 2 {
				m.SenderID, m.SenderName, m.FromMe, m.Status = "1", "", true, "read"
			}
			put(m)
			last = m
		}
		finish(&store.Conversation{ID: "x-texts", Name: p.Name, Protocol: "rcs", Status: "active", AvatarColor: p.AvatarColor,
			Participants: []store.Participant{me, p}}, last)
	}

	// 10,000 messages (paging, jumping to an old search hit).
	{
		p := store.Participant{ID: "x-big", Name: "Big Thread", Number: "+15550199004", FormattedNumber: "+15550199004", AvatarColor: "#43a047"}
		words := []string{"lake", "pizza", "tuesday", "invoice", "dog", "airport", "concert", "tickets", "rain", "garage"}
		gap := func(j int) time.Duration {
			d := time.Duration(30+(j*37)%150) * time.Second
			if j%97 == 0 {
				d += time.Hour
			}
			return d
		}
		var span time.Duration
		for j := 0; j < 10000; j++ {
			span += gap(j)
		}
		t := now.Add(-5 * time.Hour).Add(-span) // the newest message lands 5 hours ago, never in the future
		var last *store.Message
		for j := 0; j < 10000; j++ {
			t = t.Add(gap(j))
			m := &store.Message{ID: msgID(), ConversationID: "x-big10k", SenderID: p.ID, SenderName: p.Name, Status: "received",
				TS: us(t), Protocol: "rcs", Text: fmt.Sprintf("big thread %d about the %s", j, words[j%len(words)])}
			if j%3 == 0 {
				m.SenderID, m.SenderName, m.FromMe, m.Status = "1", "", true, "read"
			}
			put(m)
			last = m
		}
		finish(&store.Conversation{ID: "x-big10k", Name: p.Name, Protocol: "rcs", Status: "active", AvatarColor: p.AvatarColor,
			Participants: []store.Participant{me, p}}, last)
	}
}
