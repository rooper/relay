package main

import (
	"context"
	"flag"
	"fmt"
	"os"

	"google.golang.org/protobuf/proto"

	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"

	"relay/hub/internal/store"
)

// inspect prints which media fields a stored message has, for debugging
// attachments. It never prints message text or decryption keys.
func inspect(args []string) {
	fs := flag.NewFlagSet("inspect", flag.ExitOnError)
	dataDir := fs.String("data", "./data", "data directory")
	fs.Parse(args)
	st, err := store.Open(*dataDir)
	if err != nil {
		fmt.Fprintln(os.Stderr, "open:", err)
		os.Exit(1)
	}
	defer st.Close()
	for _, id := range fs.Args() {
		_, raw, err := st.GetMessage(context.Background(), id)
		if err != nil {
			fmt.Printf("%s: %v\n", id, err)
			continue
		}
		var msg gmproto.Message
		if err := proto.Unmarshal(raw, &msg); err != nil {
			fmt.Printf("%s: decode: %v\n", id, err)
			continue
		}
		fmt.Printf("%s: status=%s infos=%d\n", id, msg.GetMessageStatus().GetStatus(), len(msg.GetMessageInfo()))
		for i, info := range msg.GetMessageInfo() {
			mc := info.GetMediaContent()
			if mc == nil {
				fmt.Printf("  [%d] no media (text part: %v)\n", i, info.GetMessageContent() != nil)
				continue
			}
			fmt.Printf("  [%d] format=%s mime=%q size=%d dims=%dx%d mediaID=%v thumbID=%v key=%v thumbKey=%v inline=%d bytes\n",
				i, mc.GetFormat(), mc.GetMimeType(), mc.GetSize(), mc.GetDimensions().GetWidth(), mc.GetDimensions().GetHeight(),
				mc.GetMediaID() != "", mc.GetThumbnailMediaID() != "", len(mc.GetDecryptionKey()) > 0,
				len(mc.GetThumbnailDecryptionKey()) > 0, len(mc.GetMediaData()))
		}
	}
}
