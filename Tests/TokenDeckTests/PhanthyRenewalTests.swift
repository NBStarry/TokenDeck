import XCTest
import Darwin
@testable import TokenDeck

final class PhanthyRenewalTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1000)
    private func credential(_ expiry: Any = 999000, refresh: Any = "synthetic-refresh") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["account": ["keep": true], "claudeAiOauth": [
            "accessToken": "synthetic-old", "refreshToken": refresh, "expiresAt": expiry,
            "scopes": ["user:profile"], "unknown": "keep"]])
    }
    private func response(_ extra: [String: Any] = [:]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["access_token": "synthetic-new", "expires_in": 3600].merging(extra) { _, new in new })
    }
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("phanthy-renewal-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testThresholdAndReadOnlyParser() throws {
        XCTAssertEqual(CredentialStore.phanthyDirectory(["PHANTHY_CONFIG_DIR": ""]), "")
        XCTAssertEqual(CredentialStore.phanthyDirectory(["PHANTHY_CONFIG_DIR": "/tmp/config/"]), "/tmp/config/")
        XCTAssertFalse(CredentialStore.needsPhanthyRenewal(try credential(1060001), now: now))
        XCTAssertTrue(CredentialStore.needsPhanthyRenewal(try credential(1060000), now: now))
        XCTAssertFalse(CredentialStore.needsPhanthyRenewal(try credential(NSNull()), now: now))
        XCTAssertFalse(CredentialStore.needsPhanthyRenewal(try credential(true), now: now))
        XCTAssertFalse(CredentialStore.needsPhanthyRenewal(try credential(refresh: " "), now: now))
        XCTAssertThrowsError(try CredentialStore.parsePhanthyOAuth(credential(), now: now)) {
            XCTAssertEqual($0 as? CredentialStore.PhanthyCredentialError, .expired)
        }
    }

    func testMissingScopesAndSymlinkFailBeforeNetwork() async throws {
        var calls = 0
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: credential()) as? [String: Any])
        for scopes: Any? in [nil, [], ["not:allowed"], "user:profile"] {
            var oauth = try XCTUnwrap(root["claudeAiOauth"] as? [String: Any])
            oauth["scopes"] = scopes
            root["claudeAiOauth"] = oauth
            let original = try JSONSerialization.data(withJSONObject: root)
            do {
                _ = try await CredentialStore.refreshedPhanthyToken(read: { original }, save: { _, _ in XCTFail() }, request: { _ in
                    calls += 1; return (try self.response(), 200)
                }, now: { self.now })
                XCTFail()
            } catch { XCTAssertEqual(error as? CredentialStore.PhanthyCredentialError, .invalid) }
        }
        let directory = try temporaryDirectory()
        let original = directory.appendingPathComponent("synthetic.json")
        let data = try credential()
        try data.write(to: original)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent(".credentials.json"), withDestinationURL: original)
        do {
            _ = try await CredentialStore.renewPhanthyToken(environment: ["PHANTHY_CONFIG_DIR": directory.path], keychainRead: { _ in
                throw CredentialStore.PhanthyCredentialError.missing
            }, refreshRequest: { _ in calls += 1; return (try self.response(), 200) })
            XCTFail()
        } catch { XCTAssertEqual(error as? CredentialStore.PhanthyCredentialError, .readFailed) }
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(try Data(contentsOf: original), data)
    }

    func testKeychainWritePreflightFailsBeforeNetworkAndNeverUsesFallback() async throws {
        let directory = try temporaryDirectory()
        let original = try credential()
        try original.write(to: directory.appendingPathComponent(".credentials.json"))
        do {
            _ = try await CredentialStore.renewPhanthyToken(environment: ["PHANTHY_CONFIG_DIR": directory.path],
                keychainRead: { _ in original }, keychainPreflight: { _ in throw CredentialStore.PhanthyCredentialError.denied },
                refreshRequest: { _ in XCTFail("Do not rotate when label or write preflight fails"); return (Data(), 500) })
            XCTFail()
        } catch { XCTAssertEqual(error as? CredentialStore.PhanthyCredentialError, .denied) }
    }

    func testUnwritableFileDirectoryFailsBeforeNetwork() async throws {
        let directory = try temporaryDirectory()
        let file = directory.appendingPathComponent(".credentials.json")
        let original = try credential()
        try original.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        do {
            _ = try await CredentialStore.renewPhanthyToken(environment: ["PHANTHY_CONFIG_DIR": directory.path], keychainRead: { _ in
                throw CredentialStore.PhanthyCredentialError.missing
            }, refreshRequest: { _ in XCTFail("Do not rotate before a known write failure"); return (Data(), 500) })
            XCTFail()
        } catch { XCTAssertEqual(error as? CredentialStore.PhanthyCredentialError, .saveFailed) }
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testRefreshRejectsEveryRedirect() throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let source = URL(string: "https://code.phanthy.com/oauth/token")!
        let redirected = URLRequest(url: URL(string: "https://example.invalid/leak")!)
        let task = session.dataTask(with: source)
        let delegate = CredentialStore.PhanthyNoRedirect()
        for status in [301, 302, 303, 307, 308] {
            let response = try XCTUnwrap(HTTPURLResponse(url: source, statusCode: status, httpVersion: nil, headerFields: ["Location": redirected.url!.absoluteString]))
            var completed = false
            delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: redirected) { request in
                completed = true
                XCTAssertNil(request)
            }
            XCTAssertTrue(completed)
        }
    }

    func testRenewalPersistsRotationAndPreservesUnknownFields() async throws {
        for rotated in [false, true] {
            var stored = try credential()
            let token = try await CredentialStore.refreshedPhanthyToken(read: { stored }, save: { expected, data in
                XCTAssertEqual(stored, expected); stored = data
            }, request: { data in
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
                XCTAssertEqual(body, ["grant_type": "refresh_token", "client_id": "phanthy-code-cli", "refresh_token": "synthetic-refresh", "scope": "user:profile"])
                return (try self.response(rotated ? ["refresh_token": "synthetic-rotated", "scope": "user:profile"] : [:]), 200)
            }, now: { self.now })
            XCTAssertEqual(token, "synthetic-new")
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [String: Any])
            XCTAssertEqual((root["account"] as? [String: Bool])?["keep"], true)
            let oauth = try XCTUnwrap(root["claudeAiOauth"] as? [String: Any])
            XCTAssertEqual(oauth["refreshToken"] as? String, rotated ? "synthetic-rotated" : "synthetic-refresh")
            XCTAssertEqual(oauth["unknown"] as? String, "keep")
            XCTAssertEqual(oauth["expiresAt"] as? Double, 4600000)
            _ = try await CredentialStore.refreshedPhanthyToken(read: { stored }, save: { _, _ in XCTFail() }, request: { _ in
                XCTFail("Fresh credentials must not renew"); return (Data(), 500)
            }, now: { self.now })
        }
    }

    func testResponseFailuresNeverWriteOrExposeSecrets() async throws {
        let original = try credential()
        var invalid: [Data] = [Data("invalid synthetic-secret".utf8)]
        for extra: [String: Any] in [["access_token": " "], ["expires_in": true], ["expires_in": 0],
                                   ["expires_in": "3600"], ["expires_in": -1], ["expires_in": 1e308],
                                   ["refresh_token": ""], ["refresh_token": NSNull()], ["scope": "org:create_api_key"]] {
            invalid.append(try response(extra))
        }
        for data in invalid {
            do {
                _ = try await CredentialStore.refreshedPhanthyToken(read: { original }, save: { _, _ in XCTFail() }, request: { _ in (data, 200) }, now: { self.now })
                XCTFail("Invalid response accepted")
            } catch {
                XCTAssertEqual(error as? CredentialStore.PhanthyCredentialError, .refreshInvalid)
                XCTAssertFalse(error.localizedDescription.contains("synthetic"))
            }
        }
        for status in [301, 302, 307, 308, 400, 401, 403, 429, 500, 503] {
            do {
                _ = try await CredentialStore.refreshedPhanthyToken(read: { original }, save: { _, _ in XCTFail() }, request: { _ in (Data("synthetic-secret".utf8), status) }, now: { self.now })
                XCTFail()
            } catch {
                XCTAssertEqual(error as? CredentialStore.PhanthyCredentialError,
                               [400, 401, 403].contains(status) ? .refreshRejected : .refreshUnavailable)
                if [429, 503].contains(status) { XCTAssertFalse(error.localizedDescription.contains("重新登录")) }
            }
        }
        do {
            _ = try await CredentialStore.refreshedPhanthyToken(read: { original }, save: { _, _ in XCTFail() }, request: { _ in throw URLError(.timedOut) }, now: { self.now })
            XCTFail()
        } catch { XCTAssertEqual(error as? CredentialStore.PhanthyCredentialError, .refreshNetwork) }
    }

    func testWriteFailureReadbackFailureAndExternalChange() async throws {
        for failWrite in [false, true] {
            let original = try credential()
            do {
                _ = try await CredentialStore.refreshedPhanthyToken(read: { original }, save: { _, _ in
                    if failWrite { throw CocoaError(.fileWriteNoPermission) }
                }, request: { _ in (try self.response(), 200) }, now: { self.now })
                XCTFail()
            } catch { XCTAssertEqual(error as? CredentialStore.PhanthyCredentialError, .saveFailed) }
        }
        var stored = try credential()
        let external = try credential(9999999, refresh: "external-refresh")
        let token = try await CredentialStore.refreshedPhanthyToken(read: { stored }, save: { _, _ in XCTFail("Do not overwrite external login") }, request: { _ in
            stored = external
            return (try self.response(), 200)
        }, now: { self.now })
        XCTAssertEqual(token, "synthetic-old")
        XCTAssertEqual(stored, external)
    }

    func testFileSourceRenewsOnlyOnceAndKeepsKeychainPriority() async throws {
        let directory = try temporaryDirectory()
        let file = directory.appendingPathComponent(".credentials.json")
        try credential().write(to: file)
        var requests = 0
        for _ in 0..<2 {
            let token = try await CredentialStore.renewPhanthyToken(environment: ["PHANTHY_CONFIG_DIR": directory.path], keychainRead: { _ in
                throw CredentialStore.PhanthyCredentialError.missing
            }, refreshRequest: { _ in
                requests += 1; return (try self.response(), 200)
            })
            XCTAssertEqual(token, "synthetic-new")
        }
        XCTAssertEqual(requests, 1)
        let invalid = Data("{}".utf8)
        do {
            _ = try await CredentialStore.renewPhanthyToken(environment: ["PHANTHY_CONFIG_DIR": directory.path], keychainRead: { _ in invalid }, refreshRequest: { _ in
                XCTFail("Invalid keychain must not use valid fallback"); return (Data(), 500)
            })
            XCTFail()
        } catch { XCTAssertEqual(error as? CredentialStore.PhanthyCredentialError, .invalid) }
    }

    func testFileUpdateIsAtomicPrivateAndRejectsSymlinkOrConflict() throws {
        let directory = try temporaryDirectory()
        let file = directory.appendingPathComponent(".credentials.json")
        let original = try credential(), updated = try credential(9999999)
        try original.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try CredentialStore.writePhanthyFile(file, expected: original, replacement: updated)
        XCTAssertEqual(try Data(contentsOf: file), updated)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertThrowsError(try CredentialStore.writePhanthyFile(file, expected: original, replacement: original))
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try CredentialStore.writePhanthyFile(link, expected: updated, replacement: original))
        XCTAssertEqual(try Data(contentsOf: file), updated)
    }

    func testLockPreservesStaleDirectoryAndDoesNotRemoveSuccessor() async throws {
        let directory = try temporaryDirectory().appendingPathComponent("config")
        let lock = URL(fileURLWithPath: directory.path + ".lock")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -301)], ofItemAtPath: lock.path)
        var calls = 0
        let original = try credential()
        do {
            _ = try await CredentialStore.renewPhanthyToken(environment: ["PHANTHY_CONFIG_DIR": directory.path],
                keychainRead: { _ in original }, keychainPreflight: { _ in }, refreshRequest: { _ in
                    calls += 1; return (try self.response(), 200)
                })
            XCTFail()
        } catch { XCTAssertEqual(error as? CredentialStore.PhanthyCredentialError, .busy) }
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: lock.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: lock.deletingLastPathComponent().path), [lock.lastPathComponent])
        try FileManager.default.removeItem(at: lock)
        let retired = lock.appendingPathExtension("retired")
        _ = try await CredentialStore.withPhanthyLock(directory: directory.path) {
            try FileManager.default.moveItem(at: lock, to: retired)
            try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
            return "ok"
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: lock.path))
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.removeItem(at: retired)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: directory)
        do {
            _ = try await CredentialStore.withPhanthyLock(directory: directory.path) { XCTFail(); return "" }
            XCTFail()
        } catch { XCTAssertEqual(error as? CredentialStore.PhanthyCredentialError, .busy) }
        try FileManager.default.removeItem(at: lock)
    }

    @MainActor func testLiveLockWaitsThenReadsSavedCredentialsOnce() async throws {
        let directory = try temporaryDirectory().appendingPathComponent("config")
        let file = directory.deletingLastPathComponent().appendingPathComponent("fixture.json")
        try credential().write(to: file)
        var requests = 0
        @MainActor func run() async throws -> String {
            try await CredentialStore.withPhanthyLock(directory: directory.path) {
                try await CredentialStore.refreshedPhanthyToken(read: { try Data(contentsOf: file) }, save: { old, new in
                    try CredentialStore.writePhanthyFile(file, expected: old, replacement: new)
                }, request: { _ in
                    requests += 1
                    try await Task.sleep(nanoseconds: 100_000_000)
                    return (try self.response(), 200)
                }, now: { self.now })
            }
        }
        let first = Task { try await run() }
        let second = Task { try await run() }
        let tokens = try await [first.value, second.value]
        XCTAssertEqual(tokens, ["synthetic-new", "synthetic-new"])
        XCTAssertEqual(requests, 1)
    }
}
