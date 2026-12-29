import Foundation
import CryptoKit
import Security
import Darwin

// 凭据仅在内存和原官方存储之间传递，不打印 token。
enum CredentialStore {

    static func phanthyKeychainQuery(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: Any] {
        var service = "phanthy code-credentials"
        if let directory = environment["PHANTHY_CONFIG_DIR"], !directory.isEmpty {
            let digest = SHA256.hash(data: Data(directory.precomposedStringWithCanonicalMapping.utf8))
            service += "-" + digest.map { String(format: "%02x", $0) }.joined().prefix(8)
        }
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: environment["USER"] ?? NSUserName()]
    }

    enum PhanthyCredentialError: Error, LocalizedError, Equatable {
        case missing, expired, invalid, locked, denied, readFailed
        case refreshNetwork, refreshRejected, refreshUnavailable, refreshInvalid, saveFailed, changed, busy

        var errorDescription: String? {
            switch self {
            case .missing: return "未找到 Phanthy Code 登录凭据，请通过官方客户端登录"
            case .expired: return "Phanthy Code 登录已过期，请通过官方客户端更新登录后刷新"
            case .invalid: return "Phanthy Code 凭据格式异常，请通过官方客户端重新登录"
            case .locked: return "Phanthy Code 钥匙串已锁定，请解锁后刷新"
            case .denied: return "Phanthy Code 凭据不允许系统工具无提示读取，请通过官方客户端更新登录"
            case .readFailed: return "Phanthy Code 凭据读取失败，请稍后刷新"
            case .refreshNetwork: return "Phanthy Code 续期网络失败，请稍后刷新"
            case .refreshRejected: return "Phanthy Code 续期被拒绝，请通过官方客户端重新登录"
            case .refreshUnavailable: return "Phanthy Code 续期服务暂不可用，请稍后刷新"
            case .refreshInvalid: return "Phanthy Code 续期响应异常，请稍后刷新"
            case .saveFailed: return "Phanthy Code 续期凭据保存验证失败，请通过官方客户端检查登录"
            case .changed: return "Phanthy Code 登录已被其他程序更新，请重新刷新"
            case .busy: return "Phanthy Code 登录存储正忙，请稍后刷新；持续失败时请检查官方客户端"
            }
        }
    }

    static func phanthyToken(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> String {
        let data: Data
        do { data = try readPhanthyKeychain(phanthyKeychainQuery(environment: environment)) }
        catch {
            let directory = environment["PHANTHY_CONFIG_DIR"]
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".phanthy-code").path
            let url = URL(fileURLWithPath: directory.precomposedStringWithCanonicalMapping)
                .appendingPathComponent(".credentials.json")
            guard let fallback = try? Data(contentsOf: url) else { throw error }
            data = fallback
        }
        return try parsePhanthyOAuth(data)
    }

    static func parsePhanthyOAuth(_ data: Data, now: Date = Date()) throws -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = object["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let expiry = oauth["expiresAt"] else { throw PhanthyCredentialError.invalid }
        if !(expiry is NSNull) {
            guard let number = expiry as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite else { throw PhanthyCredentialError.invalid }
            guard number.doubleValue > now.timeIntervalSince1970 * 1000 else { throw PhanthyCredentialError.expired }
        }
        return token
    }

    static func readPhanthyKeychain(_ query: [String: Any]) throws -> Data {
        let (keychainPath, _) = try phanthyKeychainLocation(query)
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-a", query[kSecAttrAccount as String] as! String,
                             "-s", query[kSecAttrService as String] as! String, "-w", keychainPath]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw PhanthyCredentialError.readFailed }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
        defer { timeout.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, !data.isEmpty else { throw PhanthyCredentialError.readFailed }
        return data
    }

    static func phanthyKeychainLocation(_ query: [String: Any]) throws -> (String, SecKeychainItem) {
        guard let service = query[kSecAttrService as String] as? String,
              service == "phanthy code-credentials" || service.range(of: "^phanthy code-credentials-[0-9a-f]{8}$", options: .regularExpression) != nil,
              let account = query[kSecAttrAccount as String] as? String,
              account == (ProcessInfo.processInfo.environment["USER"] ?? NSUserName()) else {
            throw PhanthyCredentialError.denied
        }
        var referenceQuery = query
        referenceQuery[kSecReturnRef as String] = true
        referenceQuery[kSecMatchLimit as String] = kSecMatchLimitOne
        referenceQuery[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var reference: CFTypeRef?
        let status = SecItemCopyMatching(referenceQuery as CFDictionary, &reference)
        if status == errSecItemNotFound { throw PhanthyCredentialError.missing }
        guard status == errSecSuccess, let reference,
              CFGetTypeID(reference) == SecKeychainItemGetTypeID() else { throw PhanthyCredentialError.denied }
        let item = reference as! SecKeychainItem
        var keychain: SecKeychain?
        guard SecKeychainItemCopyKeychain(item, &keychain) == errSecSuccess, let keychain else {
            throw PhanthyCredentialError.readFailed
        }
        var keychainStatus: SecKeychainStatus = 0
        guard SecKeychainGetStatus(keychain, &keychainStatus) == errSecSuccess,
              keychainStatus & UInt32(kSecUnlockStateStatus) != 0 else { throw PhanthyCredentialError.locked }
        var access: SecAccess?
        var acls: CFArray?
        guard SecKeychainItemCopyAccess(item, &access) == errSecSuccess, let access,
              SecAccessCopyACLList(access, &acls) == errSecSuccess, let acls = acls as? [SecACL] else {
            throw PhanthyCredentialError.denied
        }
        var allowsDecrypt = false, allowsPartition = true
        for acl in acls {
            let authorizations = SecACLCopyAuthorizations(acl) as? [String] ?? []
            var applications: CFArray?, description: CFString?
            var flags = SecKeychainPromptSelector(rawValue: 0)
            guard SecACLCopyContents(acl, &applications, &description, &flags) == errSecSuccess else {
                throw PhanthyCredentialError.denied
            }
            if authorizations.contains(kSecACLAuthorizationDecrypt as String), flags.rawValue == 0 {
                for application in applications as? [SecTrustedApplication] ?? [] {
                    var data: CFData?
                    if SecTrustedApplicationCopyData(application, &data) == errSecSuccess, let data,
                       String(data: data as Data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters) == "/usr/bin/security" {
                        allowsDecrypt = true
                    }
                }
            }
            if authorizations.contains(kSecACLAuthorizationPartitionID as String) {
                allowsPartition = allowsPartition && description.map { phanthyAllowsSystemPartition($0 as String) } == true
            }
        }
        guard allowsDecrypt && allowsPartition else { throw PhanthyCredentialError.denied }
        var path = [CChar](repeating: 0, count: 4096)
        var length = UInt32(path.count)
        guard SecKeychainGetPath(keychain, &length, &path) == errSecSuccess else { throw PhanthyCredentialError.readFailed }
        return (String(cString: path), item)
    }

    static func phanthyAllowsSystemPartition(_ hex: String) -> Bool {
        let characters = Array(hex)
        guard characters.count.isMultiple(of: 2) else { return false }
        var bytes: [UInt8] = []
        for index in stride(from: 0, to: characters.count, by: 2) {
            guard let byte = UInt8(String(characters[index...index + 1]), radix: 16) else { return false }
            bytes.append(byte)
        }
        guard let plist = try? PropertyListSerialization.propertyList(from: Data(bytes), format: nil) as? [String: Any],
              let partitions = plist["Partitions"] as? [String] else { return false }
        return partitions.contains("apple-tool:")
    }

    static func phanthyDirectory(_ environment: [String: String]) -> String {
        (environment["PHANTHY_CONFIG_DIR"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".phanthy-code").path)
            .precomposedStringWithCanonicalMapping
    }

    static func renewPhanthyToken(environment: [String: String] = ProcessInfo.processInfo.environment,
        keychainRead: @escaping ([String: Any]) throws -> Data = readPhanthyKeychain,
        keychainPreflight: ([String: Any]) throws -> Void = { _ = try phanthyKeychainWriteCommand($0, replacement: Data()) },
        refreshRequest: (Data) async throws -> (Data, Int) = phanthyRefreshRequest) async throws -> String {
        let query = phanthyKeychainQuery(environment: environment)
        let file = URL(fileURLWithPath: phanthyDirectory(environment)).appendingPathComponent(".credentials.json")
        let read: () throws -> Data
        let save: (Data, Data) throws -> Void
        let original: Data
        var fileSource = false
        do {
            original = try keychainRead(query)
            read = { try keychainRead(query) }
            save = { try writePhanthyKeychain(query, expected: $0, replacement: $1) }
        } catch {
            guard FileManager.default.fileExists(atPath: file.path) else { throw error }
            original = try readPhanthyFile(file)
            fileSource = true
            read = { try readPhanthyFile(file) }
            save = { try writePhanthyFile(file, expected: $0, replacement: $1) }
        }
        if !needsPhanthyRenewal(original, now: Date()) { return try parsePhanthyOAuth(original) }
        if fileSource {
            guard access(file.deletingLastPathComponent().path, W_OK | X_OK) == 0 else { throw PhanthyCredentialError.saveFailed }
        } else {
            try keychainPreflight(query)
        }
        return try await withPhanthyLock(directory: phanthyDirectory(environment)) {
            try await refreshedPhanthyToken(read: read, save: save, request: refreshRequest)
        }
    }

    static func needsPhanthyRenewal(_ data: Data, now: Date) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let expiry = oauth["expiresAt"] as? NSNumber,
              CFGetTypeID(expiry) != CFBooleanGetTypeID(), expiry.doubleValue.isFinite,
              let refresh = oauth["refreshToken"] as? String,
              !refresh.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return expiry.doubleValue <= now.timeIntervalSince1970 * 1000 + 60_000
    }

    static func refreshedPhanthyToken(read: () throws -> Data, save: (Data, Data) throws -> Void,
        request: (Data) async throws -> (Data, Int), now: () -> Date = { Date() },
        isolation: isolated (any Actor)? = #isolation) async throws -> String {
        let original = try read()
        guard needsPhanthyRenewal(original, now: now()) else { return try parsePhanthyOAuth(original, now: now()) }
        guard var root = try? JSONSerialization.jsonObject(with: original) as? [String: Any],
              var oauth = root["claudeAiOauth"] as? [String: Any],
              let access = oauth["accessToken"] as? String, !access.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let refresh = oauth["refreshToken"] as? String else { throw PhanthyCredentialError.invalid }
        var body: [String: Any] = ["grant_type": "refresh_token", "refresh_token": refresh, "client_id": "phanthy-code-cli"]
        let allowed = Set(["org:create_api_key", "user:profile", "user:inference", "user:sessions:claude_code", "user:mcp_servers", "user:file_upload"])
        guard let scopes = oauth["scopes"] as? [String], !scopes.isEmpty,
              scopes.allSatisfy({ allowed.contains($0) }) else { throw PhanthyCredentialError.invalid }
        body["scope"] = scopes.joined(separator: " ")
        let response: Data, status: Int
        do { (response, status) = try await request(JSONSerialization.data(withJSONObject: body)) }
        catch { throw PhanthyCredentialError.refreshNetwork }
        guard (200..<300).contains(status) else {
            throw [400, 401, 403].contains(status) ? PhanthyCredentialError.refreshRejected : .refreshUnavailable
        }
        guard let result = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
              let token = result["access_token"] as? String, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let seconds = result["expires_in"] as? NSNumber, CFGetTypeID(seconds) != CFBooleanGetTypeID(),
              seconds.doubleValue.isFinite, seconds.doubleValue > 0 else { throw PhanthyCredentialError.refreshInvalid }
        let expiry = now().timeIntervalSince1970 * 1000 + seconds.doubleValue * 1000
        guard expiry.isFinite, expiry > now().timeIntervalSince1970 * 1000 else { throw PhanthyCredentialError.refreshInvalid }
        oauth["accessToken"] = token
        oauth["expiresAt"] = expiry
        if let value = result["refresh_token"] {
            guard let rotated = value as? String, !rotated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw PhanthyCredentialError.refreshInvalid
            }
            oauth["refreshToken"] = rotated
        }
        if let value = result["scope"] {
            guard let scope = value as? String else { throw PhanthyCredentialError.refreshInvalid }
            let received = scope.split(separator: " ").map(String.init)
            let existing = Set(scopes)
            guard received.allSatisfy({ existing.contains($0) }) else { throw PhanthyCredentialError.refreshInvalid }
            oauth["scopes"] = received
        }
        root["claudeAiOauth"] = oauth
        let updated = try JSONSerialization.data(withJSONObject: root)
        let current = try read()
        guard current == original else {
            if !needsPhanthyRenewal(current, now: now()) { return try parsePhanthyOAuth(current, now: now()) }
            throw PhanthyCredentialError.changed
        }
        do {
            try save(original, updated)
            let actual = try read()
            guard let persisted = try JSONSerialization.jsonObject(with: actual) as? NSDictionary,
                  persisted.isEqual(to: root) else { throw PhanthyCredentialError.saveFailed }
        } catch { throw PhanthyCredentialError.saveFailed }
        return try parsePhanthyOAuth(updated, now: now())
    }

    final class PhanthyNoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func phanthyRefreshRequest(_ body: Data) async throws -> (Data, Int) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = Http.timeout
        configuration.timeoutIntervalForResource = Http.timeout
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: PhanthyNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "https://code.phanthy.com/oauth/token")!, timeoutInterval: Http.timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    static func phanthyKeychainWriteCommand(_ query: [String: Any], replacement: Data) throws -> String {
        let (path, _) = try phanthyKeychainLocation(query)
        func quote(_ text: String) throws -> String {
            guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw PhanthyCredentialError.denied
            }
            return "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        var attributeQuery = query
        attributeQuery[kSecReturnAttributes as String] = true
        attributeQuery[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var attributes: CFTypeRef?
        guard SecItemCopyMatching(attributeQuery as CFDictionary, &attributes) == errSecSuccess,
              let label = (attributes as? [String: Any])?[kSecAttrLabel as String] as? String else {
            throw PhanthyCredentialError.denied
        }
        let hex = replacement.map { String(format: "%02x", $0) }.joined()
        return try "add-generic-password -U -a \(quote(query[kSecAttrAccount as String] as! String)) -s \(quote(query[kSecAttrService as String] as! String)) -l \(quote(label)) -X \(hex) \(quote(path))\n"
    }

    static func writePhanthyKeychain(_ query: [String: Any], expected: Data, replacement: Data) throws {
        let command = try phanthyKeychainWriteCommand(query, replacement: replacement)
        guard try readPhanthyKeychain(query) == expected else { throw PhanthyCredentialError.changed }
        let process = Process(), input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["-i"]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
        defer { timeout.cancel() }
        try input.fileHandleForWriting.write(contentsOf: Data(command.utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let actual = try? JSONSerialization.jsonObject(with: readPhanthyKeychain(query)) as? NSDictionary,
              let wanted = try? JSONSerialization.jsonObject(with: replacement) as? [String: Any],
              actual.isEqual(to: wanted) else { throw PhanthyCredentialError.saveFailed }
    }

    static func readPhanthyFile(_ file: URL) throws -> Data {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw PhanthyCredentialError.readFailed }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
            throw PhanthyCredentialError.denied
        }
        return try handle.readToEnd() ?? Data()
    }

    static func writePhanthyFile(_ file: URL, expected: Data, replacement: Data) throws {
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              try readPhanthyFile(file) == expected else { throw PhanthyCredentialError.changed }
        let staged = file.deletingLastPathComponent().appendingPathComponent(".tokendeck-oauth-" + UUID().uuidString)
        let descriptor = open(staged.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw PhanthyCredentialError.saveFailed }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: staged) }
        guard fchmod(descriptor, info.st_mode & 0o600) == 0 else { throw PhanthyCredentialError.saveFailed }
        try handle.write(contentsOf: replacement)
        try handle.synchronize()
        var current = stat()
        guard lstat(file.path, &current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino,
              try readPhanthyFile(file) == expected else { throw PhanthyCredentialError.changed }
        guard rename(staged.path, file.path) == 0 else { throw PhanthyCredentialError.saveFailed }
    }

    static func withPhanthyLock(directory: String, isolation: isolated (any Actor)? = #isolation,
        operation: () async throws -> String) async throws -> String {
        let path = directory + ".lock"
        let delays: [UInt64] = [0, 50, 100, 200, 400, 800, 1600]
        for delay in delays {
            if delay > 0 { try await Task.sleep(nanoseconds: delay * 1_000_000) }
            if mkdir(path, 0o700) == 0 {
                var owned = stat()
                guard lstat(path, &owned) == 0, owned.st_mode & S_IFMT == S_IFDIR,
                      owned.st_uid == getuid() else { throw PhanthyCredentialError.busy }
                defer {
                    var current = stat()
                    if lstat(path, &current) == 0, current.st_dev == owned.st_dev, current.st_ino == owned.st_ino {
                        _ = rmdir(path)
                    }
                }
                return try await operation()
            }
            guard errno == EEXIST else { throw PhanthyCredentialError.busy }
            var existing = stat()
            guard lstat(path, &existing) == 0, existing.st_mode & S_IFMT == S_IFDIR,
                  existing.st_uid == getuid() else { throw PhanthyCredentialError.busy }
        }
        throw PhanthyCredentialError.busy
    }

    // ─── Claude ───────────────────────────────────────────────
    // 1) 钥匙串 "Claude Code-credentials" → claudeAiOauth.accessToken
    // 2) 回退 ~/.claude/.credentials.json
    static func claudeToken() -> String? {
        if let raw = runSecurity(service: "Claude Code-credentials"),
           let tok = parseClaudeOAuth(raw) {
            return tok
        }
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/.credentials.json")
        if let data = try? Data(contentsOf: path),
           let str = String(data: data, encoding: .utf8),
           let tok = parseClaudeOAuth(str) {
            return tok
        }
        return nil
    }

    private static func parseClaudeOAuth(_ raw: String) -> String? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = obj["claudeAiOauth"] as? [String: Any],
              let tok = oauth["accessToken"] as? String, !tok.isEmpty else { return nil }
        return tok
    }

    // Existing entries use the macOS file-based keychain, whose interaction policy
    // is process-wide. Packaged apps isolate interaction inside the stable helper.
    static func disableAutomaticPrompts() {
        SecKeychainSetUserInteractionAllowed(false)
    }

    private static func runSecurity(service: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne]
        let (status, result) = readKeychain(query)
        guard status == errSecSuccess, let data = result else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func authorizeConfiguredCredentials() throws {
        let report = try configuredCredentialReport(read: { readKeychain($0, interactive: true).0 })
        guard report.failures.isEmpty else {
            throw NSError(domain: "KeychainAuthorization", code: 1)
        }
    }

    static func configuredCredentialReport(
        config suppliedConfig: AppConfig? = nil,
        read: ([String: Any]) -> OSStatus = readKeychainStatus,
        readPhanthy: () throws -> String = { try phanthyToken() }
    ) throws -> KeychainAuthorization.Report {
        var config = try suppliedConfig ?? JSONDecoder().decode(AppConfig.self,
            from: Data(contentsOf: AppConfigStore.configURL))
        AppConfigStore.addPhanthyIfNeeded(&config)
        var entries = config.codexAccounts.map { ($0.name, codexKeychainQuery($0.id)) }
        for service in config.services where service.enabled {
            if [.deepseek, .yicloud, .yichuan, .openRouter].contains(service.fetcher) {
                entries.append((service.title, apiKeyQuery(service.id)))
            } else if service.fetcher == .claudeOAuth {
                entries.append((service.title, [kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: "Claude Code-credentials"]))
            }
        }
        var report = KeychainAuthorization.inspect(entries: entries, read: read)
        if config.services.contains(where: { $0.enabled && $0.fetcher == .phanthyCode }) {
            report.checked += 1
            do { _ = try readPhanthy() }
            catch let error as PhanthyCredentialError { report.failures.append(error.localizedDescription) }
            catch { report.failures.append("Phanthy Code 凭据读取失败") }
        }
        return report
    }

    private static func readKeychainStatus(_ query: [String: Any]) -> OSStatus {
        readKeychain(query).0
    }

    private static func readKeychain(_ query: [String: Any], interactive: Bool = false) -> (OSStatus, Data?) {
        if KeychainBridge.isPackaged {
            return KeychainBridge.perform("read", query: query, interactive: interactive)
        }
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data)
    }

    private static func writeKeychain(_ query: [String: Any], data: Data) throws {
        if KeychainBridge.isPackaged {
            try checkKeychain(KeychainBridge.perform("write", query: query, data: data, interactive: true).0)
            return
        }
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            try checkKeychain(SecItemAdd(item as CFDictionary, nil))
        } else { try checkKeychain(status) }
    }

    // ─── Codex / GPT ──────────────────────────────────────────
    struct CodexCreds: Codable, Sendable, Equatable {
        let accessToken: String
        let accountId: String
        var userId: String = ""
        var name: String? = nil
        var email: String? = nil
        var idToken: String? = nil
        var refreshToken: String? = nil
        var lastRefresh: String? = nil

        private func tokenDate(_ claim: String) -> Date? {
            guard let value = CredentialStore.jwtClaims(accessToken)[claim] as? NSNumber,
                  CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else { return nil }
            return Date(timeIntervalSince1970: value.doubleValue)
        }

        var accessTokenExpiresAt: Date? { tokenDate("exp") }
        var accessTokenIssuedAt: Date? { tokenDate("iat") }
        var lastRefreshDate: Date? {
            guard let lastRefresh else { return nil }
            return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(lastRefresh))
                ?? (try? Date.ISO8601FormatStyle().parse(lastRefresh))
        }

        func isNewer(than other: Self) -> Bool {
            let expiry = accessTokenExpiresAt, otherExpiry = other.accessTokenExpiresAt
            if let expiry, let otherExpiry, expiry != otherExpiry { return expiry > otherExpiry }
            if let issued = accessTokenIssuedAt, let otherIssued = other.accessTokenIssuedAt,
               issued != otherIssued { return issued > otherIssued }
            let refresh = lastRefreshDate, otherRefresh = other.lastRefreshDate
            if let refresh, let otherRefresh, refresh != otherRefresh { return refresh > otherRefresh }
            if (expiry == nil) != (otherExpiry == nil) { return expiry != nil }
            return refresh != nil && otherRefresh == nil
        }

        static func orderedCandidates(current: Self?, saved: Self?) -> [Self] {
            guard let current else { return saved.map { [$0] } ?? [] }
            guard let saved, saved != current, saved.identity == current.identity else { return [current] }
            return saved.isNewer(than: current) ? [saved, current] : [current, saved]
        }

        var canLoginToCLI: Bool {
            guard let idToken, !idToken.isEmpty, let refreshToken, !refreshToken.isEmpty else { return false }
            return !accessToken.isEmpty && !accountId.isEmpty && !userId.isEmpty
        }

        func cliAuthData() throws -> Data {
            guard canLoginToCLI else { throw CodexAccountSwitcher.SwitchError.incomplete }
            var object: [String: Any] = ["auth_mode": "chatgpt", "OPENAI_API_KEY": NSNull(),
                "tokens": ["access_token": accessToken, "account_id": accountId,
                           "id_token": idToken!, "refresh_token": refreshToken!]]
            if let lastRefresh { object["last_refresh"] = lastRefresh }
            return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }

        var displayName: String {
            let profile = CredentialStore.jwtClaims(accessToken)["https://api.openai.com/profile"] as? [String: Any]
            for value in [name, profile?["name"] as? String, email, profile?["email"] as? String] {
                if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return value }
            }
            return "Codex 账号 " + identity.suffix(6)
        }

        var identity: String {
            let data = try! JSONEncoder().encode([accountId, userId])
            return "codex-" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }

    enum CodexCredResult: Sendable {
        case ok(CodexCreds)
        case missingFile          // 未找到 auth.json
        case parseError           // 解析失败
        case incomplete           // 字段不全
    }

    static var codexAuthURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/auth.json")
    }

    /// 轻量 stat() 指纹快路径：供 5s identityTimer 判断 auth.json 是否变动，避免每 5s 解码 JWT。
    static func codexAuthFingerprint(at url: URL = codexAuthURL) -> FileFingerprint {
        FileFingerprint.measure(at: url)
    }

    static func codexCreds() -> CodexCredResult {
        return codexCreds(at: codexAuthURL)
    }

    static func codexCreds(at selectedURL: URL) -> CodexCredResult {
        guard selectedURL.isFileURL else { return .parseError }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: selectedURL.path, isDirectory: &isDirectory) else {
            return .missingFile
        }
        let path = isDirectory.boolValue ? selectedURL.appendingPathComponent("auth.json") : selectedURL
        guard FileManager.default.fileExists(atPath: path.path) else { return .missingFile }
        guard let data = try? Data(contentsOf: path) else { return .parseError }
        return parseCodexCredentials(data)
    }

    static func parseCodexCredentials(_ data: Data) -> CodexCredResult {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return .parseError }
        let tokens = obj["tokens"] as? [String: Any]
        let access = (tokens?["access_token"] as? String) ?? (obj["access_token"] as? String)
        let account = (tokens?["account_id"] as? String) ?? (obj["account_id"] as? String)
        guard let a = access, let acc = account, !a.isEmpty, !acc.isEmpty else { return .incomplete }
        let claims = jwtClaims(a)
        let auth = claims["https://api.openai.com/auth"] as? [String: Any]
        let idClaims = jwtClaims((tokens?["id_token"] as? String) ?? (obj["id_token"] as? String) ?? "")
        let user = (auth?["chatgpt_user_id"] as? String)
            ?? (idClaims["sub"] as? String) ?? (claims["sub"] as? String) ?? ""
        // Without a user identity, a shared workspace ID could merge different people.
        guard !user.isEmpty else { return .incomplete }
        return .ok(CodexCreds(accessToken: a, accountId: acc, userId: user, name: idClaims["name"] as? String, email: idClaims["email"] as? String,
            idToken: (tokens?["id_token"] as? String) ?? (obj["id_token"] as? String),
            refreshToken: (tokens?["refresh_token"] as? String) ?? (obj["refresh_token"] as? String),
            lastRefresh: obj["last_refresh"] as? String))
    }

    private static func jwtClaims(_ token: String) -> [String: Any] {
        let pieces = token.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 3 else { return [:] }
        var payload = String(pieces[1]).replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return claims
    }

    private static let codexKeychainService = "app.tokenusagedashboard.codex"

    private static func codexKeychainQuery(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: codexKeychainService,
         kSecAttrAccount as String: id]
    }

    static func savedCodexCredentials(_ id: String) -> CodexCreds? {
        let (status, data) = readKeychain(codexKeychainQuery(id))
        guard status == errSecSuccess, let data,
              let creds = try? JSONDecoder().decode(CodexCreds.self, from: data),
              creds.identity == id else { return nil }
        return creds
    }

    static func saveCodexCredentials(_ creds: CodexCreds) throws {
        try writeKeychain(codexKeychainQuery(creds.identity), data: JSONEncoder().encode(creds))
    }

    static func removeCodexCredentials(_ id: String) throws {
        let query = codexKeychainQuery(id)
        let packaged = KeychainBridge.isPackaged
        let status = packaged
            ? KeychainBridge.perform("delete", query: query, interactive: false).0
            : SecItemDelete(query as CFDictionary)
        try finishCodexRemoval(id, status: status, packaged: packaged, run: KeychainBridge.runHelperProcess)
    }

    static func finishCodexRemoval(_ id: String, status: OSStatus, packaged: Bool,
                                   run: (URL, [String], Data, TimeInterval) -> KeychainBridge.HelperRunResult?) throws {
        if status == errSecSuccess || status == errSecItemNotFound { return }
        // 旧副本的 ACL 可能不信任当前 helper；仅对同一服务、同一账号尝试系统工具。
        if packaged, !id.isEmpty, !id.hasPrefix("-"), !id.utf8.contains(0),
           let result = run(URL(fileURLWithPath: "/usr/bin/security"),
                            ["delete-generic-password", "-s", codexKeychainService, "-a", id],
                            Data(), KeychainBridge.nonInteractiveTimeout),
           !result.timedOut, result.terminationStatus == 0 || result.terminationStatus == 44 { return }
        try checkKeychain(status)
    }

    private static func checkKeychain(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "钥匙串操作失败（\(status)）"])
        }
    }

    private static func apiKeyQuery(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "app.tokenusagedashboard.api",
         kSecAttrAccount as String: id]
    }

    static func apiKey(_ id: String) throws -> String? {
        let (status, data) = readKeychain(apiKeyQuery(id))
        if status == errSecItemNotFound { return nil }
        try checkKeychain(status)
        guard let data, let key = String(data: data, encoding: .utf8), !key.isEmpty else {
            throw NSError(domain: "APIKey", code: 1)
        }
        return key
    }

    static func saveAPIKey(_ key: String, id: String) throws {
        try writeKeychain(apiKeyQuery(id), data: Data(key.utf8))
    }

    // ─── New-API 兼容网关 ─────────────────────────────────────
    // 凭证文件默认放在 ~/.config/usage-bar/<service-id>.json:
    // {"baseUrl","accessToken","userId","quotaPerUnit","currency"}
    struct NewAPICreds {
        let baseURL: String
        let accessToken: String
        let userId: Int
        let quotaPerUnit: Double
        let currency: String
    }

    enum NewAPICredResult {
        case ok(NewAPICreds)
        case missingFile(String)
        case invalidPath
        case incomplete
    }

    static func newAPICreds(fileName: String) -> NewAPICredResult {
        guard let path = newAPICredURL(fileName: fileName) else { return .invalidPath }
        guard FileManager.default.fileExists(atPath: path.path) else { return .missingFile(path.path) }
        guard let data = try? Data(contentsOf: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return .incomplete }

        guard let base = (obj["baseUrl"] as? String)?.trimmingCharacters(in: .whitespaces), !base.isEmpty,
              let token = (obj["accessToken"] as? String), !token.isEmpty
        else { return .incomplete }
        let userId = (obj["userId"] as? Int) ?? Int(obj["userId"] as? String ?? "") ?? 0
        let qpu = (obj["quotaPerUnit"] as? Double)
            ?? (obj["quotaPerUnit"] as? Int).map(Double.init)
            ?? 500000
        let currency = (obj["currency"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "$"
        return .ok(NewAPICreds(baseURL: base, accessToken: token, userId: userId,
                               quotaPerUnit: qpu, currency: currency))
    }

    private static func newAPICredURL(fileName: String) -> URL? {
        let clean = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !clean.hasPrefix("/"), !clean.contains("..") else { return nil }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/usage-bar", isDirectory: true)
            .appendingPathComponent(clean)
    }
}
