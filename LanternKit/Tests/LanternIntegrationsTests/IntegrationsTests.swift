import CoreGraphics
import Foundation
import ImageIO
import LanternCore
@testable import LanternIntegrations
import Testing

@Suite struct LampstandTests {
    @Test func sundayStartIsTodayDuringService() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try #require(TimeZone(identifier: "Pacific/Auckland"))
        // Sunday 20 Dec 2026, 10:30 NZDT.
        let sundayMorning = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 10, minute: 30)))
        let start = LampstandClient.upcomingServiceStart(after: sundayMorning, calendar: cal)
        #expect(cal.component(.day, from: start) == 20)
        #expect(cal.component(.hour, from: start) == 10)
        // Friday → the coming Sunday.
        let friday = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 21)))
        #expect(cal.component(.day, from: LampstandClient.upcomingServiceStart(after: friday, calendar: cal)) == 20)
        // Sunday evening → next week.
        let evening = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 19)))
        #expect(cal.component(.day, from: LampstandClient.upcomingServiceStart(after: evening, calendar: cal)) == 27)
    }

    @Test func pkceChallengeIsBase64URL() {
        let p = PKCE()
        #expect(p.verifier.count == 64)
        #expect(!p.challenge.contains("=") && !p.challenge.contains("+") && !p.challenge.contains("/"))
        #expect(p.challenge.count == 43)
    }
}

@Suite struct YouTubeTests {
    @Test func quotaErrorFallsBack() {
        let body = #"{"error":{"code":403,"message":"quota","errors":[{"reason":"quotaExceeded"}]}}"#
        let e = YouTubeClient.apiError(403, Data(body.utf8))
        #expect(e == .quotaExceeded)
        #expect(e.shouldFallBack)
    }

    @Test func parsesStreamInfoPreferringRTMPS() {
        let item: [String: Any] = [
            "id": "s1",
            "cdn": ["ingestionInfo": [
                "streamName": "abcd-efgh", "ingestionAddress": "rtmp://a.rtmp.youtube.com/live2",
                "rtmpsIngestionAddress": "rtmps://a.rtmps.youtube.com/live2",
                "rtmpsBackupIngestionAddress": "rtmps://b.rtmps.youtube.com/live2?backup=1",
            ]],
        ]
        let info = YouTubeClient.streamInfo(item)
        #expect(info?.streamKey == "abcd-efgh")
        #expect(info?.ingestURL == "rtmps://a.rtmps.youtube.com/live2")
        #expect(info?.backupIngestURL == "rtmps://b.rtmps.youtube.com/live2?backup=1")
    }
}

@Suite struct ThumbnailTests {
    @Test func squareArtworkBecomesA16x9JPEG() throws {
        let side = 900
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(red: 0.8, green: 0.3, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let art = try #require(ctx.makeImage())
        let jpeg = try #require(YouTubeThumbnail.make(from: art))
        #expect(jpeg.count < 2_000_000)
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let out = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(out.width == 1280 && out.height == 720)
    }

    @Test func wideArtworkFillsTheFrame() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(data: nil, width: 1920, height: 1080, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.8, blue: 0.2, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let wide = try #require(ctx.makeImage())
        let jpeg = try #require(YouTubeThumbnail.make(from: wide))
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let out = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(out.width == 1280 && out.height == 720)
        // The corner is the artwork's green, not a darkened blurred background.
        let data = try #require(out.dataProvider?.data as Data?)
        #expect(data[1] > 180)
    }

    /// `LANTERN_THUMB_IN=art.jpg LANTERN_THUMB_OUT=thumb.jpg swift test --filter ThumbnailTests`
    /// renders a real thumbnail to look at.
    @Test func rendersAThumbnailToLookAt() throws {
        let env = ProcessInfo.processInfo.environment
        guard let input = env["LANTERN_THUMB_IN"], let output = env["LANTERN_THUMB_OUT"] else { return }
        let jpeg = try #require(YouTubeThumbnail.make(from: try Data(contentsOf: URL(fileURLWithPath: input))))
        try jpeg.write(to: URL(fileURLWithPath: output))
    }

    @Test func lampstandSeriesArtworkDecodes() throws {
        let json = #"{"id":"s1","location":"city","starts_at":"2026-12-20T10:00:00+13:00","title":"Joy","series_artwork":{"url":"https://example.org/a.png","width":1400,"height":1400},"series_artwork_wide":{"url":"https://example.org/w.png","width":1920,"height":1080}}"#
        let s = try ServiceInfo.decoder().decode(ServiceInfo.self, from: Data(json.utf8))
        #expect(s.seriesArtwork?.url == "https://example.org/a.png")
        #expect(s.seriesArtworkWide?.width == 1920)
    }
}
