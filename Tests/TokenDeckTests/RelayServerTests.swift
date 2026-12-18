import Network
import XCTest
@testable import TokenDeck

final class RelayServerTests: XCTestCase {
    func testPeerAddressBoundaries() {
        let allowed = ["127.8.1.1", "10.0.0.1", "172.16.0.1", "172.31.255.254", "192.168.0.1",
                       "100.64.0.1", "100.127.255.254", "::1", "fe80::1", "febf::1", "fc00::1",
                       "fdff::1", "::ffff:192.168.1.2", "::ffff:100.64.0.1"]
        let denied = ["0.0.0.0", "8.8.8.8", "172.15.255.255", "172.32.0.1", "192.169.0.1",
                      "100.63.255.255", "100.128.0.1", "::", "fec0::1", "fe7f::1", "ff02::1",
                      "2001:db8::1", "::ffff:8.8.8.8", "::127.0.0.1", "example.com"]
        for peer in allowed { XCTAssertTrue(RelayServer.allowsPeer(.init(peer)), peer) }
        for peer in denied { XCTAssertFalse(RelayServer.allowsPeer(.init(peer)), peer) }
    }

    func testBearerRequiresExactBytesInHeader() {
        let server = RelayServer(settings: .init(port: 0, secret: "test-123")) { Data("{}".utf8) }
        for token in ["test-123", "Test-123", "test-124", "test-12", "test-1234", ""] {
            let request = "GET /usage HTTP/1.1\r\nauthorization: Bearer \(token)\r\n\r\n"
            let expected = token == "test-123" ? 200 : 401
            XCTAssertTrue(server.route(request).starts(with: "HTTP/1.1 \(expected) ".utf8))
        }
        let bodyOnly = "GET /usage HTTP/1.1\r\n\r\nAuthorization: Bearer test-123\r\n"
        XCTAssertTrue(server.route(bodyOnly).starts(with: "HTTP/1.1 401 ".utf8))
    }

    private func waitUntil(_ condition: () -> Bool) throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    func testExcessConnectionIsClosedAndSlotsAreReclaimed() throws {
        let server = RelayServer(settings: .init(port: 0, secret: "test")) { Data("{}".utf8) }
        server.start()
        defer { server.stop() }
        try waitUntil { server.boundPort != nil }
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: XCTUnwrap(server.boundPort)))
        let clients = (0...32).map { _ in NWConnection(host: "127.0.0.1", port: port, using: .tcp) }
        defer { clients.forEach { $0.cancel() } }
        for client in clients.prefix(32) { client.start(queue: .global()) }
        try waitUntil { server.activeSessionCount == 32 }
        let excess = clients[32]
        let closed = expectation(description: "33rd client rejected before request timeout")
        excess.start(queue: .global())
        excess.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, done, error in
            XCTAssertTrue(done || error != nil)
            XCTAssertTrue(data?.isEmpty ?? true)
            closed.fulfill()
        }
        wait(for: [closed], timeout: 2)
        XCTAssertEqual(server.activeSessionCount, 32)
        clients.forEach { $0.cancel() }
        try waitUntil { server.activeSessionCount == 0 }
    }

    func testNonReadingClientCannotRetainSendSlot() throws {
        let requested = expectation(description: "large response requested")
        let server = RelayServer(settings: .init(port: 0, secret: "test"), requestTimeout: 0.5) {
            requested.fulfill()
            return Data(repeating: 65, count: 8 * 1024 * 1024)
        }
        server.start()
        defer { server.stop() }
        try waitUntil { server.boundPort != nil }
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: XCTUnwrap(server.boundPort)))
        let client = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        defer { client.cancel() }
        client.start(queue: .global())
        let req = "GET /usage HTTP/1.1\r\nAuthorization: Bearer test\r\n\r\n"
        client.send(content: Data(req.utf8), completion: .idempotent)
        wait(for: [requested], timeout: 2)
        try waitUntil { server.activeSessionCount == 0 }
    }
}
