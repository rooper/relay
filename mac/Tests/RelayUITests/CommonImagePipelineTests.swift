import AppKit
import ImageIO
import RelayCore
@testable import RelayUI
import UniformTypeIdentifiers
import XCTest

private final class CommonCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func hit() { lock.lock(); n += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }
}

private enum CommonTestImages {
    /// A solid-colour PNG.
    static func png(width: Int, height: Int, rgb: (CGFloat, CGFloat, CGFloat)) -> Data {
        let data = NSMutableData()
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return Data() }
        ctx.setFillColor(CGColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = ctx.makeImage() else { return Data() }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
        return data as Data
    }

    /// RGBA (0…255) at (x, y) from the top-left.
    static func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> [Int] {
        var px = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return px.map(Int.init)
    }
}

@MainActor
final class CommonImagePipelineTests: XCTestCase {
    private let message = Message(id: "m1", seq: 1, conversationId: "c1", ts: 1)
    private let photo = Attachment(index: 0, kind: "image", mime: "image/png", width: 3000, height: 1000, hasThumbnail: true)

    func testInitialsAvatarWithoutHub() async throws {
        let pipeline = try CommonImagePipeline(source: nil)
        let key = AvatarKey(participantId: "p1", initials: "AF", colorHex: "#e57373", isGroup: false)
        XCTAssertNil(pipeline.cachedAvatar(key, diameter: 40, scale: 2))
        let image = await pipeline.avatar(key, diameter: 40, scale: 2)
        XCTAssertEqual(image.width, 80)
        XCTAssertEqual(image.height, 80)
        XCTAssertTrue(pipeline.cachedAvatar(key, diameter: 40, scale: 2) === image, "memory hit returns the same image")
        XCTAssertEqual(CommonTestImages.pixel(image, 0, 0)[3], 0, "outside the circle is transparent")
        let top = CommonTestImages.pixel(image, 40, 6)
        XCTAssertGreaterThan(top[3], 200)
        XCTAssertGreaterThan(top[0], top[2], "the colour (#e57373, reddish) fills the circle")
        XCTAssertEqual(pipeline.stats.avatarRenders, 1)
    }

    func testGlyphsForUnknownPeopleAndGroups() async throws {
        let pipeline = try CommonImagePipeline(source: nil)
        let person = await pipeline.avatar(AvatarKey(participantId: "", initials: "", colorHex: "", isGroup: false), diameter: 40, scale: 1)
        let group = await pipeline.avatar(AvatarKey(participantId: "", initials: "", colorHex: "", isGroup: true), diameter: 40, scale: 1)
        let plain = CommonAvatarRenderer.render(AvatarKey(participantId: "", initials: "", colorHex: "", isGroup: false), pixels: 40, photo: nil)
        XCTAssertNotNil(plain)
        // A white glyph sits in the middle of the neutral circle.
        let mid = CommonTestImages.pixel(person, 20, 14)
        XCTAssertGreaterThan(mid[0], 230)
        XCTAssertGreaterThan(mid[2], 230)
        XCTAssertNotEqual(CommonTestImages.pixel(group, 12, 16), CommonTestImages.pixel(person, 12, 16), "group glyph differs")
    }

    func testPhotoFillsTheCircleAndConcurrentRequestsShareOneFetch() async throws {
        let calls = CommonCallCounter()
        let blue = CommonTestImages.png(width: 200, height: 100, rgb: (0, 0, 1))
        let source = CommonClosureMediaSource(avatar: { id in
            calls.hit()
            try await Task.sleep(nanoseconds: 50_000_000)
            return id == "p1" ? blue : nil
        }, attachment: { _, _, _ in nil })
        let pipeline = try CommonImagePipeline(source: source)
        let key = AvatarKey(participantId: "p1", initials: "AF", colorHex: "#e57373", isGroup: false)
        let tasks = (0..<10).map { _ in Task { await pipeline.avatar(key, diameter: 30, scale: 2).width } }
        var images: [Int] = []
        for t in tasks { images.append(await t.value) }
        XCTAssertEqual(images, Array(repeating: 60, count: 10))
        XCTAssertEqual(calls.count, 1, "in-flight requests are deduplicated")
        XCTAssertEqual(pipeline.stats.avatarJoins, 9)
        let img = try XCTUnwrap(pipeline.cachedAvatar(key, diameter: 30, scale: 2))
        let centre = CommonTestImages.pixel(img, 30, 30)
        XCTAssertGreaterThan(centre[2], 200)
        XCTAssertLessThan(centre[0], 40, "the photo, not the initials colour")

        // No photo (404): initials, cached for good.
        let none = AvatarKey(participantId: "p2", initials: "BS", colorHex: "#64b5f6", isGroup: false)
        _ = await pipeline.avatar(none, diameter: 30, scale: 2)
        XCTAssertNotNil(pipeline.cachedAvatar(none, diameter: 30, scale: 2))
        XCTAssertEqual(pipeline.stats.photoFailures, 0)
    }

    func testPhotoFetchFailureShowsInitialsAndCountsIt() async throws {
        let source = CommonClosureMediaSource(avatar: { _ in throw APIError(statusCode: nil, message: "Can't reach hub") },
                                              attachment: { _, _, _ in nil })
        let pipeline = try CommonImagePipeline(source: source)
        let key = AvatarKey(participantId: "p1", initials: "AF", colorHex: "#e57373", isGroup: false)
        let image = await pipeline.avatar(key, diameter: 40, scale: 1)
        XCTAssertEqual(image.width, 40)
        XCTAssertEqual(pipeline.stats.photoFailures, 1)
        XCTAssertNotNil(pipeline.cachedAvatar(key, diameter: 40, scale: 1), "kept until the retry interval passes")
    }

    func testThumbnailsDecodeWithinMaxPixelAndAreShared() async throws {
        let calls = CommonCallCounter()
        let wide = CommonTestImages.png(width: 3000, height: 1000, rgb: (1, 0, 0))
        let source = CommonClosureMediaSource(avatar: { _ in nil }, attachment: { id, index, thumb in
            calls.hit()
            XCTAssertEqual(id, "m1")
            XCTAssertEqual(index, 0)
            XCTAssertTrue(thumb, "asks for the hub's preview when it has one")
            try await Task.sleep(nanoseconds: 30_000_000)
            return wide
        })
        let pipeline = try CommonImagePipeline(source: source)
        let msg = message, att = photo
        let tasks = (0..<5).map { _ in
            Task {
                let img = try await pipeline.thumbnail(msg, att, maxPixel: 300)
                return [img?.width ?? 0, img?.height ?? 0]
            }
        }
        var sizes: [[Int]] = []
        for t in tasks { sizes.append(try await t.value) }
        XCTAssertEqual(sizes, Array(repeating: [300, 100], count: 5))
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(pipeline.cachedThumbnail(message, photo, maxPixel: 300)?.width, 300)
        XCTAssertNil(pipeline.cachedThumbnail(message, photo, maxPixel: 600), "another size is another entry")

        // Files and videos without a preview have no thumbnail at all.
        let file = Attachment(index: 1, kind: "file", name: "a.pdf")
        let video = Attachment(index: 2, kind: "video", hasThumbnail: false)
        let fileThumb = try await pipeline.thumbnail(message, file, maxPixel: 300)
        let videoThumb = try await pipeline.thumbnail(message, video, maxPixel: 300)
        XCTAssertNil(fileThumb)
        XCTAssertNil(videoThumb)
        XCTAssertEqual(calls.count, 1)
    }

    func testThumbnailErrorsUseV1Wording() async throws {
        let source = CommonClosureMediaSource(avatar: { _ in nil }, attachment: { id, _, _ in
            id == "missing" ? nil : Data("not an image".utf8)
        })
        let pipeline = try CommonImagePipeline(source: source)
        let missing = Message(id: "missing", seq: 1, conversationId: "c", ts: 1)
        await assertThrows(CommonMediaError.notAvailable) { _ = try await pipeline.thumbnail(missing, self.photo, maxPixel: 100) }
        await assertThrows(CommonMediaError.undecodable) { _ = try await pipeline.thumbnail(self.message, self.photo, maxPixel: 100) }
        XCTAssertNil(pipeline.cachedThumbnail(message, photo, maxPixel: 100), "failures aren't cached")
        XCTAssertEqual(pipeline.stats.thumbnailFailures, 2)

        let offline = try CommonImagePipeline(source: nil)
        await assertThrows(CommonMediaError.noHub) { _ = try await offline.thumbnail(self.message, self.photo, maxPixel: 100) }
        XCTAssertEqual(CommonMediaError.notAvailable.localizedDescription, "Not available")
    }

    func testHexAndPixelHelpers() {
        XCTAssertEqual(CommonAvatarRenderer.rgb(hex: "#ff0080")?.r, 1)
        XCTAssertNil(CommonAvatarRenderer.rgb(hex: ""))
        XCTAssertNil(CommonAvatarRenderer.rgb(hex: "#12345"))
        XCTAssertEqual(CommonAvatarRenderer.pixels(diameter: 40, scale: 2), 80)
        XCTAssertEqual(CommonAvatarRenderer.pixels(diameter: 0, scale: 2), 1)
        XCTAssertEqual(CommonAvatarRenderer.pixels(diameter: .infinity, scale: 2), 1)
        XCTAssertEqual(CommonAvatarRenderer.pixels(diameter: 10_000, scale: 2), 2048)
    }

    private func assertThrows(_ expected: CommonMediaError, file: StaticString = #filePath, line: UInt = #line,
                              _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("expected \(expected.message)", file: file, line: line)
        } catch let error as CommonMediaError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
    }
}
