import AppKit
import RelayCore

// Laid-out rows. All frames are in row coordinates (y down) measured from the
// row's *incoming* edge: x = 0 is the left edge for incoming bubbles. Cells
// mirror each block for outgoing bubbles (x' = width − x − w); the inside of
// a block (`…Rel` frames) is never mirrored.

/// Everything a row's layout depends on (the cache verifies it on every hit).
struct ThreadRowInput: Sendable, Hashable {
    var row: ThreadRow
    var isGroup: Bool
    var readOnly: Bool
    /// Group sender label for bubbles that show a name.
    var senderLabel: String = ""
    /// "You" / sender of the quoted message.
    var quoteName: String = ""
    /// Timestamp separator text, or the download note.
    var derived: String = ""
    /// Reaction summary (tooltip), only for bubbles with reactions.
    var reactionSummary: String = ""
    var avatar: AvatarKey?
}

struct ThreadBadgeItem: Sendable, Hashable {
    var text: ThreadMeasuredText
    var origin: CGPoint
}

struct ThreadBadgeLayout: Sendable, Hashable {
    var frame: CGRect
    var items: [ThreadBadgeItem]
    var mine: Bool
    var tooltip: String
}

struct ThreadQuoteLayout: Sendable, Hashable {
    var frame: CGRect
    var barRel: CGRect
    var name: ThreadMeasuredText?
    var nameOrigin: CGPoint
    var text: ThreadMeasuredText
    var textOrigin: CGPoint
}

enum ThreadAttachmentStyle: Sendable, Hashable {
    /// Photo / video thumbnail tile.
    case visual(video: Bool)
    /// Icon, name and size.
    case chip(symbol: String, title: ThreadMeasuredText, subtitle: ThreadMeasuredText,
              iconRel: CGRect, titleOrigin: CGPoint, subtitleOrigin: CGPoint)
}

struct ThreadAttachmentLayout: Sendable, Hashable {
    var attachment: Attachment
    var frame: CGRect
    var style: ThreadAttachmentStyle
    var tooltip: String
    /// Fallback content for a visual tile with no preview: name and size.
    var fileTitle: String
    var fileSubtitle: String
    /// v1: an outgoing photo still uploading shows a small spinner in its corner.
    var sending: Bool = false
    /// v1: a click opens Quick Look, except on a pending file chip.
    var openable: Bool = true
}

struct ThreadFailedLayout: Sendable, Hashable {
    var frame: CGRect
    var iconRel: CGRect
    var text: ThreadMeasuredText
    var textOrigin: CGPoint
}

struct ThreadLinksLayout: Sendable, Hashable {
    var frame: CGRect
    var tryAgain: ThreadMeasuredText
    var tryAgainRel: CGRect
    var delete: ThreadMeasuredText
    var deleteRel: CGRect
}

struct ThreadPaddedText: Sendable, Hashable {
    var frame: CGRect
    var text: ThreadMeasuredText
    var textOrigin: CGPoint
}

struct ThreadBubbleLayout: Sendable, Hashable {
    var message: Message
    var fromMe: Bool
    var flags: BubbleFlags
    var canReact: Bool
    var avatar: CGRect?
    var avatarKey: AvatarKey?
    var senderName: ThreadPaddedText?
    var quote: ThreadQuoteLayout?
    var attachments: [ThreadAttachmentLayout]
    /// Bubble background (includes the tail strip). nil for jumbo emoji or no text.
    var bubble: CGRect?
    /// The text block (bubble or jumbo); `textRel` is relative to `textBlock`.
    var textBlock: CGRect?
    var textRel: CGRect
    var text: ThreadMeasuredText?
    var jumbo: Bool
    var badge: ThreadBadgeLayout?
    var failed: ThreadFailedLayout?
    var links: ThreadLinksLayout?
    var note: ThreadPaddedText?
    var noteIsError: Bool
    var status: ThreadPaddedText?
    var reactButton: CGRect?
    /// Sending: bubble and text at 70%.
    var dimmed: Bool
    var tooltip: String
}

enum ThreadItemBody: Sendable, Hashable {
    /// "Load earlier messages".
    case earlier(ThreadMeasuredText, top: CGFloat)
    /// Timestamp separator or info row: centered caption at `top`.
    case caption(ThreadMeasuredText, top: CGFloat)
    case bubble(ThreadBubbleLayout)
}

struct ThreadCacheKey: Sendable, Hashable {
    var id: String
    var content: Int
    var bucket: Int
}

/// One laid-out row of the thread.
struct ThreadItemLayout: Sendable, Hashable {
    var id: String
    var key: ThreadCacheKey
    var input: ThreadRowInput?
    var height: CGFloat
    var body: ThreadItemBody

    var message: Message? {
        switch body {
        case .bubble(let b): return b.message
        case .caption, .earlier: return nil
        }
    }

    /// Real content rows (not the "Load earlier" row): scroll anchors.
    var isAnchor: Bool {
        if case .earlier = body { return false }
        return true
    }
}

/// Per-thread tools for laying out rows (TextKit stack, formatters).
final class ThreadWorker {
    let measurer = ThreadTextMeasurer()
    let formatters = ThreadFormatters()
    let detector: NSDataDetector?

    init(detector: NSDataDetector?) { self.detector = detector }
}

enum ThreadRowLayouter {
    static let earlierId = "__earlier"
    static let earlierText = "Load earlier messages"

    static func earlier(bucket: Int, worker: ThreadWorker) -> ThreadItemLayout {
        let width = ThreadMetrics.width(ofBucket: bucket)
        let t = worker.measurer.measure(ThreadTextSpec(text: earlierText, role: .link, maxLines: 1),
                                        maxWidth: max(40, width - 2 * ThreadMetrics.hPad))
        return ThreadItemLayout(id: earlierId, key: ThreadCacheKey(id: earlierId, content: 0, bucket: bucket),
                                input: nil, height: 10 + t.height + 10, body: .earlier(t, top: 10))
    }

    /// Lays out one row `bucket` wide.
    static func layout(_ input: ThreadRowInput, key: ThreadCacheKey, worker: ThreadWorker) -> ThreadItemLayout {
        let width = ThreadMetrics.width(ofBucket: key.bucket)
        switch input.row.kind {
        case .timestamp:
            let t = worker.measurer.measure(ThreadTextSpec(text: input.derived, role: .captionCentered),
                                            maxWidth: max(20, width - 2 * ThreadMetrics.hPad))
            return ThreadItemLayout(id: input.row.id, key: key, input: input, height: 14 + t.height + 6,
                                    body: .caption(t, top: 14))
        case .info(let m):
            let t = worker.measurer.measure(ThreadTextSpec(text: m.text.isEmpty ? "Conversation update" : m.text,
                                                           role: .captionCentered),
                                            maxWidth: max(20, width - 2 * ThreadMetrics.hPad))
            return ThreadItemLayout(id: input.row.id, key: key, input: input, height: 6 + t.height + 6,
                                    body: .caption(t, top: 6))
        case .bubble(let m, let flags, let repliedTo):
            let b = bubble(m, flags: flags, repliedTo: repliedTo, input: input, width: width, worker: worker)
            return ThreadItemLayout(id: input.row.id, key: key, input: input, height: b.height, body: .bubble(b.layout))
        }
    }

    // MARK: - Bubble rows (v1 BubbleRow)

    private static func bubble(_ m: Message, flags: BubbleFlags, repliedTo: Message?, input: ThreadRowInput,
                               width W: CGFloat, worker: ThreadWorker) -> (layout: ThreadBubbleLayout, height: CGFloat) {
        let M = ThreadMetrics.self
        let measurer = worker.measurer
        let fromMe = m.fromMe
        let canReact = ThreadTextTools.canReact(m, readOnly: input.readOnly)
        let hasAvatarSlot = input.isGroup && !fromMe
        let hasReactions = !m.reactions.isEmpty
        let tail = M.tail

        // Column: what's left after the padding, the far-side spacer, the react button and the avatar slot.
        var available = W - 2 * M.hPad - M.farSide - M.hSpacing
        if canReact { available -= M.reactButton + M.hSpacing }
        if hasAvatarSlot { available -= M.avatar + M.hSpacing }
        let A = max(60, floor(available))
        let colX = M.hPad + (hasAvatarSlot ? M.avatar + M.hSpacing : 0)

        var y: CGFloat = 0           // column-relative
        var colWidth: CGFloat = 0
        var first = true
        func advance(_ h: CGFloat) -> CGFloat {
            if !first { y += M.columnSpacing }
            first = false
            let top = y
            y += h
            return top
        }

        // Sender name (padding horizontal 14; 8 below when there's a badge).
        var senderName: ThreadPaddedText?
        if flags.showSenderName && !input.senderLabel.isEmpty {
            let t = measurer.measure(ThreadTextSpec(text: oneLine(input.senderLabel), role: .caption, maxLines: 1),
                                     maxWidth: max(20, A - 28))
            let top = advance(t.height + (hasReactions ? 8 : 0))
            senderName = ThreadPaddedText(frame: CGRect(x: colX, y: top, width: t.width + 28, height: t.height),
                                          text: t, textOrigin: CGPoint(x: 14, y: 0))
            colWidth = max(colWidth, t.width + 28)
        }

        // Reply quote.
        var quote: ThreadQuoteLayout?
        if repliedTo != nil || !m.replyToId.isEmpty {
            let boxW = max(60, min(M.maxMedia, A - tail))
            let textMax = max(20, boxW - 20 - 3 - 6)
            var name: ThreadMeasuredText?
            let body: ThreadMeasuredText
            if let r = repliedTo {
                if !input.quoteName.isEmpty {
                    name = measurer.measure(ThreadTextSpec(text: oneLine(input.quoteName), role: .captionBold, maxLines: 1),
                                            maxWidth: textMax)
                }
                let text = r.text.isEmpty ? (r.attachments.isEmpty ? "Message" : "Attachment") : r.text
                body = measurer.measure(ThreadTextSpec(text: text, role: .caption, maxLines: 2), maxWidth: textMax)
            } else {
                body = measurer.measure(ThreadTextSpec(text: "Reply to an earlier message", role: .caption), maxWidth: textMax)
            }
            let contentH = (name.map { $0.height + 1 } ?? 0) + body.height
            let boxH = contentH + 10
            let top = advance(boxH)
            quote = ThreadQuoteLayout(frame: CGRect(x: colX + tail, y: top, width: boxW, height: boxH),
                                      barRel: CGRect(x: 10, y: 5, width: 3, height: contentH),
                                      name: name, nameOrigin: CGPoint(x: 19, y: 5),
                                      text: body, textOrigin: CGPoint(x: 19, y: 5 + (name.map { $0.height + 1 } ?? 0)))
            colWidth = max(colWidth, tail + boxW)
        }

        // Attachments.
        var attachments: [ThreadAttachmentLayout] = []
        for a in m.attachments {
            let al = attachment(a, message: m, maxWidth: max(40, A - tail), worker: worker)
            let top = advance(al.size.height)
            var placed = al.layout
            placed.frame = CGRect(x: colX + tail, y: top, width: al.size.width, height: al.size.height)
            attachments.append(placed)
            colWidth = max(colWidth, tail + al.size.width)
        }

        // Text bubble or jumbo emoji.
        var bubbleRect: CGRect?
        var textBlock: CGRect?
        var textRel = CGRect.zero
        var text: ThreadMeasuredText?
        var jumbo = false
        var badge: ThreadBadgeLayout?
        if !m.subject.isEmpty || !m.text.isEmpty {
            jumbo = m.subject.isEmpty && ThreadTextTools.isJumboEmoji(m.text)
            if jumbo {
                let t = measurer.measure(ThreadTextSpec(text: m.text, role: .jumbo), maxWidth: max(20, A - 12))
                let top = advance(t.height)
                textBlock = CGRect(x: colX, y: top, width: t.width + 12, height: t.height)
                textRel = CGRect(x: 6, y: 0, width: t.width, height: t.height)
                text = t
                colWidth = max(colWidth, t.width + 12)
            } else {
                let links = ThreadTextTools.links(in: m.text, detector: worker.detector)
                let spec = ThreadTextSpec(text: m.text, role: .body(fromMe: fromMe), subject: m.subject, links: links)
                let t = measurer.measure(spec, maxWidth: max(20, A - 24 - tail))
                let bw = t.width + 24 + tail
                let bh = t.height + 14
                let top = advance(bh)
                let r = CGRect(x: colX, y: top, width: bw, height: bh)
                bubbleRect = r
                textBlock = r
                textRel = CGRect(x: fromMe ? 12 : 12 + tail, y: 7, width: t.width, height: t.height)
                text = t
                colWidth = max(colWidth, bw)
            }
            if hasReactions, let block = textBlock {
                // Overlay at the outer top corner, offset 14 out and 14 up (v1 ReactionBadge offset).
                let b = badgeLayout(m.reactions, tooltip: input.reactionSummary, maxWidth: min(M.maxBadge, A), measurer: measurer)
                // Never past the column's start (a wide badge beside a narrow bubble stays in the row).
                badge = ThreadBadgeLayout(frame: CGRect(x: max(colX, block.maxX + 14 - b.size.width), y: block.minY - 14,
                                                        width: b.size.width, height: b.size.height),
                                          items: b.items, mine: b.mine, tooltip: input.reactionSummary)
            }
        } else if hasReactions {
            let b = badgeLayout(m.reactions, tooltip: input.reactionSummary, maxWidth: min(M.maxBadge, A), measurer: measurer)
            let top = advance(b.size.height)
            badge = ThreadBadgeLayout(frame: CGRect(x: colX, y: top, width: b.size.width, height: b.size.height),
                                      items: b.items, mine: b.mine, tooltip: input.reactionSummary)
            colWidth = max(colWidth, b.size.width)
        }

        // Failed note (+ Try Again / Delete for messages that never reached the phone), download notes.
        var failed: ThreadFailedLayout?
        var links: ThreadLinksLayout?
        var note: ThreadPaddedText?
        var noteIsError = false
        if m.isFailed {
            let noteW = min(M.maxNote, A)
            let icon = CGSize(width: 12, height: 12)
            let t = measurer.measure(ThreadTextSpec(text: m.statusText.isEmpty ? "Not delivered" : "Not delivered: \(m.statusText)",
                                                    role: .failed),
                                     maxWidth: max(20, noteW - 12 - icon.width - 4))
            let h = max(icon.height, t.height)
            let top = advance(h)
            let w = 6 + icon.width + 4 + t.width + 6
            failed = ThreadFailedLayout(frame: CGRect(x: colX, y: top, width: w, height: h),
                                        iconRel: CGRect(x: 6, y: (h - icon.height) / 2, width: icon.width, height: icon.height),
                                        text: t, textOrigin: CGPoint(x: 6 + icon.width + 4, y: (h - t.height) / 2))
            colWidth = max(colWidth, w)
            if m.isPending {
                let a = measurer.measure(ThreadTextSpec(text: "Try Again", role: .linkCaption, maxLines: 1), maxWidth: 200)
                let d = measurer.measure(ThreadTextSpec(text: "Delete", role: .linkCaption, maxLines: 1), maxWidth: 200)
                let lh = max(a.height, d.height)
                let ltop = advance(lh)
                let lw = 6 + a.width + 10 + d.width + 6
                links = ThreadLinksLayout(frame: CGRect(x: colX, y: ltop, width: lw, height: lh),
                                          tryAgain: a, tryAgainRel: CGRect(x: 6, y: 0, width: a.width, height: a.height),
                                          delete: d, deleteRel: CGRect(x: 6 + a.width + 10, y: 0, width: d.width, height: d.height))
                colWidth = max(colWidth, lw)
            }
        } else if m.status == "pending_download" || m.status == "download_failed" {
            noteIsError = m.status == "download_failed"
            let t = measurer.measure(ThreadTextSpec(text: input.derived, role: noteIsError ? .failed : .caption),
                                     maxWidth: max(20, min(M.maxNote, A)))
            let top = advance(t.height)
            note = ThreadPaddedText(frame: CGRect(x: colX, y: top, width: t.width, height: t.height),
                                    text: t, textOrigin: .zero)
            colWidth = max(colWidth, t.width)
        }

        // Status line.
        var status: ThreadPaddedText?
        if let line = flags.statusLine {
            let t = measurer.measure(ThreadTextSpec(text: line, role: .status, maxLines: 1), maxWidth: max(20, A - 12))
            let top = advance(t.height)
            status = ThreadPaddedText(frame: CGRect(x: colX, y: top, width: t.width + 12, height: t.height),
                                      text: t, textOrigin: CGPoint(x: 6, y: 0))
            colWidth = max(colWidth, t.width + 12)
        }

        // A badge wider than its bubble can reach back over the sender name: push the
        // rest of the column down until it clears the name.
        if let name = senderName, let bd = badge, let block = textBlock {
            let nameText = CGRect(x: name.frame.minX + name.textOrigin.x, y: name.frame.minY,
                                  width: name.text.width, height: name.text.height)
            let overlap = nameText.maxY + 1 - bd.frame.minY
            if overlap > 0, bd.frame.minX < nameText.maxX, bd.frame.maxX > nameText.minX {
                let below = block.minY
                func down(_ r: CGRect) -> CGRect { r.minY >= below - 14.5 ? r.offsetBy(dx: 0, dy: overlap) : r }
                if let r = quote?.frame { quote?.frame = down(r) }
                for i in attachments.indices { attachments[i].frame = down(attachments[i].frame) }
                bubbleRect = bubbleRect.map(down)
                textBlock = textBlock.map(down)
                badge?.frame = down(bd.frame)
                if let r = failed?.frame { failed?.frame = down(r) }
                if let r = links?.frame { links?.frame = down(r) }
                if let r = note?.frame { note?.frame = down(r) }
                if let r = status?.frame { status?.frame = down(r) }
                y += overlap
            }
        }

        // Row: HStack(alignment: .bottom) of avatar, column, react button; top padding by run and badge.
        let colH = y
        let statusPad: CGFloat = flags.statusLine == nil ? 0 : 16
        var contentH = colH
        if hasAvatarSlot && flags.showAvatar { contentH = max(contentH, M.avatar + statusPad) }
        if canReact { contentH = max(contentH, M.reactButton + (flags.statusLine == nil ? 4 : 20)) }
        let topPad: CGFloat = flags.startsRun ? (hasReactions ? 16 : 8) : (hasReactions ? 14 : 2)
        let colTop = topPad + contentH - colH
        let rowH = ceil(topPad + contentH)

        func shift(_ r: CGRect) -> CGRect { r.offsetBy(dx: 0, dy: colTop) }
        senderName?.frame.origin.y += colTop
        quote?.frame.origin.y += colTop
        for i in attachments.indices { attachments[i].frame.origin.y += colTop }
        bubbleRect = bubbleRect.map(shift)
        textBlock = textBlock.map(shift)
        badge?.frame.origin.y += colTop
        failed?.frame.origin.y += colTop
        links?.frame.origin.y += colTop
        note?.frame.origin.y += colTop
        status?.frame.origin.y += colTop

        var avatar: CGRect?
        if hasAvatarSlot && flags.showAvatar {
            avatar = CGRect(x: M.hPad, y: topPad + contentH - M.avatar - statusPad, width: M.avatar, height: M.avatar)
        }
        var reactButton: CGRect?
        if canReact {
            reactButton = CGRect(x: colX + colWidth + M.hSpacing,
                                 y: topPad + contentH - M.reactButton - (flags.statusLine == nil ? 4 : 20),
                                 width: M.reactButton, height: M.reactButton)
        }

        let layout = ThreadBubbleLayout(
            message: m, fromMe: fromMe, flags: flags, canReact: canReact,
            avatar: avatar, avatarKey: avatar == nil ? nil : input.avatar,
            senderName: senderName, quote: quote, attachments: attachments,
            bubble: bubbleRect, textBlock: textBlock, textRel: textRel, text: text, jumbo: jumbo,
            badge: badge, failed: failed, links: links, note: note, noteIsError: noteIsError, status: status,
            reactButton: reactButton, dimmed: m.isPending && m.status == "sending",
            tooltip: worker.formatters.full(m.date))
        return (layout, rowH)
    }

    private static func oneLine(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ")
    }

    // MARK: Attachments (v1 AttachmentView)

    private static func attachment(_ a: Attachment, message m: Message, maxWidth: CGFloat,
                                   worker: ThreadWorker) -> (layout: ThreadAttachmentLayout, size: CGSize) {
        let M = ThreadMetrics.self
        let kindLabel: String
        switch a.kind {
        case "audio": kindLabel = "Audio"
        case "video": kindLabel = "Video"
        case "image": kindLabel = "Photo"
        default: kindLabel = "Attachment"
        }
        let fileTitle = a.name.isEmpty ? kindLabel : a.name
        let fileSubtitle = a.size > 0 ? worker.formatters.bytes(a.size) : kindLabel
        let visual = a.kind == "image" || (!m.isPending && a.kind == "video" && a.hasThumbnail)
        if visual {
            let size = visualSize(a, maxWidth: maxWidth)
            return (ThreadAttachmentLayout(attachment: a, frame: .zero, style: .visual(video: a.kind == "video"),
                                           tooltip: a.name, fileTitle: fileTitle, fileSubtitle: fileSubtitle,
                                           sending: m.isPending && !m.isFailed), size)
        }
        let symbol: String
        let title: String
        let subtitle: String
        if m.isPending {
            symbol = "arrow.up.circle"
            title = a.name.isEmpty ? "Sending attachment…" : a.name
            subtitle = m.isFailed ? "Not sent" : "Sending…"
        } else {
            switch a.kind {
            case "audio": symbol = "waveform"
            case "video": symbol = "film"
            default: symbol = a.mime.contains("vcard") ? "person.crop.square" : "doc"
            }
            title = fileTitle
            subtitle = fileSubtitle
        }
        let chipW = max(80, min(M.maxMedia, maxWidth))
        let textMax = max(20, chipW - 24 - 30 - 10)
        let t = worker.measurer.measure(ThreadTextSpec(text: oneLine(title), role: .fileTitle, maxLines: 1), maxWidth: textMax)
        let s = worker.measurer.measure(ThreadTextSpec(text: oneLine(subtitle), role: .caption, maxLines: 1), maxWidth: textMax)
        let icon = CGSize(width: 30, height: 22)
        let stackH = t.height + 1 + s.height
        let contentH = max(icon.height, stackH)
        let h = 18 + contentH
        let style = ThreadAttachmentStyle.chip(
            symbol: symbol, title: t, subtitle: s,
            iconRel: CGRect(x: 12, y: 9 + (contentH - icon.height) / 2, width: icon.width, height: icon.height),
            titleOrigin: CGPoint(x: 12 + 30 + 10, y: 9 + (contentH - stackH) / 2),
            subtitleOrigin: CGPoint(x: 12 + 30 + 10, y: 9 + (contentH - stackH) / 2 + t.height + 1))
        return (ThreadAttachmentLayout(attachment: a, frame: .zero, style: style, tooltip: a.name,
                                       fileTitle: fileTitle, fileSubtitle: fileSubtitle, openable: !m.isPending),
                CGSize(width: chipW, height: h))
    }

    /// v1 sizing: aspect-fit in 260 × 260 (4:3 when unknown), scaled down to the column,
    /// with a minimum side so extreme aspect ratios stay visible.
    static func visualSize(_ a: Attachment, maxWidth: CGFloat) -> CGSize {
        let M = ThreadMetrics.self
        var aspect: CGFloat = 4.0 / 3.0
        if a.width > 0, a.height > 0 {
            aspect = CGFloat(a.width) / CGFloat(a.height)
        }
        if !aspect.isFinite || aspect <= 0 { aspect = 4.0 / 3.0 }
        let side = min(M.maxMedia, max(M.minMediaSide, maxWidth))
        var size = aspect >= 1 ? CGSize(width: side, height: side / aspect) : CGSize(width: side * aspect, height: side)
        size.width = max(M.minMediaSide, size.width)
        size.height = max(M.minMediaSide, size.height)
        return CGSize(width: ceil(size.width), height: ceil(size.height))
    }

    // MARK: Reaction badge (v1 ReactionBadge)

    private static func badgeLayout(_ reactions: [Reaction], tooltip: String, maxWidth: CGFloat,
                                    measurer: ThreadTextMeasurer) -> (items: [ThreadBadgeItem], size: CGSize, mine: Bool) {
        struct Piece { var emoji: ThreadMeasuredText; var count: ThreadMeasuredText? }
        let contentMax = max(30, maxWidth - 12)
        var pieces: [Piece] = []
        var used: CGFloat = 0
        var overflow = 0
        let reserve = measurer.measure(ThreadTextSpec(text: "+\(reactions.count)", role: .badgeCount, maxLines: 1), maxWidth: 200)
        for (i, r) in reactions.enumerated() {
            let e = measurer.measure(ThreadTextSpec(text: r.emoji, role: .badgeEmoji, maxLines: 1), maxWidth: 60)
            let c = r.participantIds.count > 1
                ? measurer.measure(ThreadTextSpec(text: "\(r.participantIds.count)", role: .badgeCount, maxLines: 1), maxWidth: 60)
                : nil
            let w = e.width + (c?.width ?? 0) + (pieces.isEmpty ? 0 : 1)
            let isLast = i == reactions.count - 1
            let needed = used + w + (isLast ? 0 : 1 + reserve.width)
            if needed > contentMax && !pieces.isEmpty {
                overflow = reactions.count - i
                break
            }
            pieces.append(Piece(emoji: e, count: c))
            used += w
        }
        var overflowText: ThreadMeasuredText?
        if overflow > 0 {
            overflowText = measurer.measure(ThreadTextSpec(text: "+\(overflow)", role: .badgeCount, maxLines: 1), maxWidth: 200)
        }
        var contentH: CGFloat = 0
        for p in pieces { contentH = max(contentH, p.emoji.height, p.count?.height ?? 0) }
        contentH = max(contentH, overflowText?.height ?? 0)
        var items: [ThreadBadgeItem] = []
        var x: CGFloat = 6
        for (i, p) in pieces.enumerated() {
            if i > 0 { x += 1 }
            items.append(ThreadBadgeItem(text: p.emoji, origin: CGPoint(x: x, y: 3 + (contentH - p.emoji.height) / 2)))
            x += p.emoji.width
            if let c = p.count {
                items.append(ThreadBadgeItem(text: c, origin: CGPoint(x: x, y: 3 + (contentH - c.height) / 2)))
                x += c.width
            }
        }
        if let o = overflowText {
            x += 1
            items.append(ThreadBadgeItem(text: o, origin: CGPoint(x: x, y: 3 + (contentH - o.height) / 2)))
            x += o.width
        }
        return (items, CGSize(width: ceil(x + 6), height: ceil(contentH + 6)), reactions.contains { $0.fromMe })
    }
}
