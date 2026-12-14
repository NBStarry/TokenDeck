import XCTest
import AppKit
import Vision
@testable import TokenDeck

final class RelayPairingTests: XCTestCase {
    @MainActor func testDisplayedQRCodeDecodesToPairingPayload() throws {
        let text = try XCTUnwrap(RelayPairingCode(
            url: "http://100.112.169.100:8787",
            secret: String(repeating: "a", count: 43)).json)
        let image = try XCTUnwrap(qrImage(text))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 204, pixelsHigh: 204,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 204, height: 204).fill()
        context.imageInterpolation = .none
        image.draw(in: NSRect(x: 12, y: 12, width: 180, height: 180))
        NSGraphicsContext.restoreGraphicsState()
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage), options: [:]).perform([request])
        XCTAssertEqual(request.results?.first?.payloadStringValue, text)
    }

    func testPairingCodeHasVersionAndEscapesValues() throws {
        let text = try XCTUnwrap(RelayPairingCode(url: "http://192.168.1.2:8787", secret: "quote\"test").json)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 1)
        XCTAssertEqual(json["kind"] as? String, "tokendeck-relay")
        XCTAssertEqual(json["secret"] as? String, "quote\"test")
    }

    func testRelayIncludesDisplaySettingsWithoutCredentialPaths() throws {
        var config = AppConfig.default
        config.refreshSeconds = 120
        config.alerts.enabled = false
        config.services[0].enabled = false
        let service = config.services[2]
        let data = relayPayloadJSON(states: [.init(config: service, status: .loading)], lastUpdated: nil, config: config)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let display = try XCTUnwrap(json["config"] as? [String: Any])
        XCTAssertEqual(display["refreshSeconds"] as? Int, 120)
        XCTAssertEqual((display["alerts"] as? [String: Any])?["enabled"] as? Bool, false)
        let services = try XCTUnwrap(display["services"] as? [[String: Any]])
        XCTAssertEqual(services.count, 2)
        XCTAssertEqual(services[1]["enabled"] as? Bool, false)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("phanrouter.json"))
        XCTAssertNil(display["codexAccounts"])
    }
}
