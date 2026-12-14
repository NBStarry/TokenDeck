import XCTest
import Security
@testable import TokenDeck

final class PhanthyKeychainTests: XCTestCase {
    func testOfficialRotationAndUnsafeKeychainStates() async throws {
        guard ProcessInfo.processInfo.environment["TOKENDECK_KEYCHAIN_TEST"] == "1" else {
            throw XCTSkip("Opt in to an isolated synthetic keychain")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("phanthy-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("synthetic.keychain-db").path
        let password = "synthetic-test-password"
        var keychain: SecKeychain?
        let create = Process()
        create.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        create.arguments = ["create-keychain", "-p", password, path]
        create.standardOutput = FileHandle.nullDevice
        create.standardError = FileHandle.nullDevice
        try create.run()
        create.waitUntilExit()
        XCTAssertEqual(create.terminationStatus, 0)
        XCTAssertEqual(path.withCString { SecKeychainOpen($0, &keychain) }, errSecSuccess)
        let created = try XCTUnwrap(keychain)
        defer { SecKeychainDelete(created) }
        var environment = ProcessInfo.processInfo.environment
        environment["PHANTHY_CONFIG_DIR"] = directory.path
        var query = CredentialStore.phanthyKeychainQuery(environment: environment)
        query[kSecMatchSearchList as String] = [created]
        var service = try XCTUnwrap(query[kSecAttrService as String] as? String)
        let account = try XCTUnwrap(query[kSecAttrAccount as String] as? String)
        func write(_ token: String, trusted: String? = nil) throws {
            let data = try JSONSerialization.data(withJSONObject: ["claudeAiOauth": ["accessToken": token, "expiresAt": 4_000_000_000_000]])
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
            var arguments = ["add-generic-password", "-U", "-a", account, "-s", service,
                             "-w", String(decoding: data, as: UTF8.self)]
            if let trusted { arguments += ["-T", trusted] }
            process.arguments = arguments + [path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
            defer { timeout.cancel() }
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        try write("synthetic-first", trusted: "/usr/bin/security")
        XCTAssertEqual(try CredentialStore.parsePhanthyOAuth(CredentialStore.readPhanthyKeychain(query)), "synthetic-first")
        try write("synthetic-rotated")
        XCTAssertEqual(try CredentialStore.parsePhanthyOAuth(CredentialStore.readPhanthyKeychain(query)), "synthetic-rotated")
        func accessSnapshot() throws -> [String] {
            let (_, item) = try CredentialStore.phanthyKeychainLocation(query)
            var access: SecAccess?, list: CFArray?
            XCTAssertEqual(SecKeychainItemCopyAccess(item, &access), errSecSuccess)
            XCTAssertEqual(SecAccessCopyACLList(try XCTUnwrap(access), &list), errSecSuccess)
            return try (try XCTUnwrap(list as? [SecACL])).map { acl in
                var applications: CFArray?, description: CFString?
                var flags = SecKeychainPromptSelector(rawValue: 0)
                XCTAssertEqual(SecACLCopyContents(acl, &applications, &description, &flags), errSecSuccess)
                let trusted = try (applications as? [SecTrustedApplication] ?? []).map { application in
                    var bytes: CFData?
                    XCTAssertEqual(SecTrustedApplicationCopyData(application, &bytes), errSecSuccess)
                    return (try XCTUnwrap(bytes) as Data).base64EncodedString()
                }.sorted()
                return "\(SecACLCopyAuthorizations(acl) as? [String] ?? [])|\(flags.rawValue)|\(description as String? ?? "")|\(trusted)"
            }.sorted()
        }
        let partition = Process()
        partition.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        partition.arguments = ["set-generic-password-partition-list", "-a", account, "-s", service,
                               "-S", "apple-tool:", "-k", password, path]
        partition.standardOutput = FileHandle.nullDevice
        partition.standardError = FileHandle.nullDevice
        try partition.run()
        partition.waitUntilExit()
        XCTAssertEqual(partition.terminationStatus, 0)
        let attributesUpdate = Process()
        attributesUpdate.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        attributesUpdate.arguments = ["add-generic-password", "-U", "-a", account, "-s", service,
                                      "-l", "synthetic-custom-label", "-D", "synthetic-kind", "-j", "synthetic-comment", path]
        attributesUpdate.standardInput = FileHandle.nullDevice
        attributesUpdate.standardOutput = FileHandle.nullDevice
        attributesUpdate.standardError = FileHandle.nullDevice
        try attributesUpdate.run()
        attributesUpdate.waitUntilExit()
        XCTAssertEqual(attributesUpdate.terminationStatus, 0)
        func attributeSnapshot() throws -> NSDictionary {
            var attributeQuery = query
            attributeQuery[kSecReturnAttributes as String] = true
            attributeQuery[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
            var result: CFTypeRef?
            XCTAssertEqual(SecItemCopyMatching(attributeQuery as CFDictionary, &result), errSecSuccess)
            var attributes = try XCTUnwrap(result as? [String: Any])
            attributes.removeValue(forKey: kSecAttrModificationDate as String)
            return attributes as NSDictionary
        }
        let originalAttributes = try attributeSnapshot()
        let originalAccess = try accessSnapshot()
        let before = try CredentialStore.readPhanthyKeychain(query)
        let replacement = try JSONSerialization.data(withJSONObject: ["claudeAiOauth": [
            "accessToken": "synthetic-renewed", "refreshToken": "synthetic-rotation", "expiresAt": 4_000_000_000_000]])
        try CredentialStore.writePhanthyKeychain(query, expected: before, replacement: replacement)
        XCTAssertEqual(try CredentialStore.parsePhanthyOAuth(CredentialStore.readPhanthyKeychain(query)), "synthetic-renewed")
        XCTAssertEqual(try accessSnapshot(), originalAccess)
        XCTAssertEqual(try attributeSnapshot(), originalAttributes)
        XCTAssertThrowsError(try CredentialStore.writePhanthyKeychain(query, expected: before, replacement: before))
        XCTAssertEqual(try CredentialStore.parsePhanthyOAuth(CredentialStore.readPhanthyKeychain(query)), "synthetic-renewed")
        let expired = try JSONSerialization.data(withJSONObject: ["claudeAiOauth": [
            "accessToken": "synthetic-expired", "refreshToken": "synthetic-refresh", "expiresAt": 1,
            "scopes": ["user:profile"]]])
        try CredentialStore.writePhanthyKeychain(query, expected: CredentialStore.readPhanthyKeychain(query), replacement: expired)
        let invalidLabel = Process()
        invalidLabel.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        invalidLabel.arguments = ["add-generic-password", "-U", "-a", account, "-s", service, "-l", "synthetic\nlabel", path]
        invalidLabel.standardInput = FileHandle.nullDevice
        invalidLabel.standardOutput = FileHandle.nullDevice
        invalidLabel.standardError = FileHandle.nullDevice
        try invalidLabel.run()
        invalidLabel.waitUntilExit()
        XCTAssertEqual(invalidLabel.terminationStatus, 0)
        XCTAssertThrowsError(try CredentialStore.phanthyKeychainWriteCommand(query, replacement: Data())) {
            XCTAssertEqual($0 as? CredentialStore.PhanthyCredentialError, .denied)
        }
        do {
            _ = try await CredentialStore.renewPhanthyToken(environment: environment,
                keychainRead: { _ in try CredentialStore.readPhanthyKeychain(query) },
                keychainPreflight: { _ in _ = try CredentialStore.phanthyKeychainWriteCommand(query, replacement: Data()) },
                refreshRequest: { _ in XCTFail("Invalid label must not rotate credentials"); return (Data(), 500) })
            XCTFail()
        } catch { XCTAssertEqual(error as? CredentialStore.PhanthyCredentialError, .denied) }
        var keychainPath = [CChar](repeating: 0, count: 4096)
        var pathLength = UInt32(keychainPath.count)
        XCTAssertEqual(SecKeychainGetPath(created, &pathLength, &keychainPath), errSecSuccess)
        guard URL(fileURLWithPath: String(cString: keychainPath)).resolvingSymlinksInPath()
                == URL(fileURLWithPath: path).resolvingSymlinksInPath() else {
            XCTFail("Refuse to lock unexpected path: \(String(cString: keychainPath)); expected \(path)")
            return
        }
        XCTAssertEqual(SecKeychainLock(created), errSecSuccess)
        XCTAssertThrowsError(try CredentialStore.readPhanthyKeychain(query)) {
            XCTAssertEqual($0 as? CredentialStore.PhanthyCredentialError, .locked)
        }
        XCTAssertEqual(password.withCString { SecKeychainUnlock(created, UInt32(password.utf8.count), $0, true) }, errSecSuccess)
        environment["PHANTHY_CONFIG_DIR"] = directory.path + "-untrusted"
        service = try XCTUnwrap(CredentialStore.phanthyKeychainQuery(environment: environment)[kSecAttrService as String] as? String)
        query[kSecAttrService as String] = service
        try write("synthetic-untrusted", trusted: "")
        XCTAssertThrowsError(try CredentialStore.readPhanthyKeychain(query)) {
            XCTAssertEqual($0 as? CredentialStore.PhanthyCredentialError, .denied)
        }
    }
}
