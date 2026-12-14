import Foundation
import CryptoKit
import Darwin

struct RelaySettings: Codable, Equatable {
    var port: Int
    var secret: String
}

enum RelayConfigStore {
    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/usage-bar/relay.json")
    }

    static func loadOrCreate() -> RelaySettings {
        loadOrCreate(at: fileURL)
    }

    static func loadOrCreate(at url: URL) -> RelaySettings {
        if let data = try? Data(contentsOf: url),
           let s = try? JSONDecoder().decode(RelaySettings.self, from: data) {
            return s
        }
        let secret = randomSecret()
        let s = RelaySettings(port: 8787, secret: secret)
        write(s, to: url)
        return s
    }

    private static func randomSecret() -> String {
        let key = SymmetricKey(size: .bits256)
        let data = key.withUnsafeBytes { Data($0) }
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func write(_ s: RelaySettings, to url: URL = fileURL) {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        guard let data = try? enc.encode(s) else { return }
        let tmp = dir.appendingPathComponent(".relay-\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            return
        }
        if Darwin.rename(tmp.path, url.path) != 0 {
            try? fm.removeItem(at: tmp)
        }
    }
}
