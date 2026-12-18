import Foundation
import Darwin

// 读取 / 落地 config.json。位置:~/.config/usage-bar/config.json。
// 仅在文件不存在时写入默认配置；文件损坏时先留存 .bak 备份而不静默覆盖。
enum AppConfigStore {
    static var configURL: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/usage-bar", isDirectory: true)
        return dir.appendingPathComponent("config.json")
    }

    static func load() -> AppConfig {
        load(configURL: configURL)
    }

    static func load(
        configURL: URL,
        agyAvailable: Bool = AntigravityQuotaFetcher.findExecutable() != nil
    ) -> AppConfig {
        let fm = FileManager.default

        if fm.fileExists(atPath: configURL.path) {
            if let data = try? Data(contentsOf: configURL),
               var cfg = try? JSONDecoder().decode(AppConfig.self, from: data) {
                migrateLegacyServiceTitles(&cfg)
                addPhanthyIfNeeded(&cfg)
                ensureBuiltInAntigravityServices(&cfg, defaultEnabled: agyAvailable)
                return cfg
            }
            // 配置存在但损坏：保留 .bak 备份，绝不静默覆盖原文件。
            backupCorruptedConfig(at: configURL)
            var fallback = AppConfig.default
            addPhanthyIfNeeded(&fallback)
            ensureBuiltInAntigravityServices(&fallback, defaultEnabled: agyAvailable)
            return fallback
        }

        // 文件确实不存在：写入默认配置并返回。
        var def = AppConfig.default
        addPhanthyIfNeeded(&def)
        ensureBuiltInAntigravityServices(&def, defaultEnabled: agyAvailable)
        try? save(def, to: configURL)
        return def
    }

    static func migrateLegacyServiceTitles(_ config: inout AppConfig) {
        for (index, service) in config.services.enumerated() {
            guard (service.id == "yichuan" || service.fetcher == .yichuan), service.title == "Yichuan" else { continue }
            config.services[index] = ServiceConfig(id: service.id, title: "安澜智能", accent: service.accent,
                                                   enabled: service.enabled, category: service.category, fetcher: service.fetcher,
                                                   credentialFile: service.credentialFile, display: service.display)
        }
    }

    static func addPhanthyIfNeeded(_ config: inout AppConfig) {
        guard !config.services.contains(where: { $0.id == "phanthy-code" || $0.fetcher == .phanthyCode }) else { return }
        config.services.append(ServiceConfig(id: "phanthy-code", title: "Phanthy Code", accent: "#7C5CFC",
                                             category: .apiUsage, fetcher: .phanthyCode))
    }

    static func save(_ cfg: AppConfig) throws {
        try save(cfg, to: configURL)
    }

    static func save(_ cfg: AppConfig, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        let data = try enc.encode(cfg)
        try writeAtomicPrivate(data, to: url)
    }

    static func ensureBuiltInAntigravityServices(_ cfg: inout AppConfig, defaultEnabled: Bool) {
        let existingIDs = Set(cfg.services.map(\.id))
        for candidate in AppConfig.antigravityDefaultServices(enabled: defaultEnabled)
        where !existingIDs.contains(candidate.id) {
            cfg.services.append(candidate)
        }
    }

    static func backupURL(for url: URL) -> URL {
        url.appendingPathExtension("bak")
    }

    private static func backupCorruptedConfig(at url: URL) {
        let bak = backupURL(for: url)
        if let raw = try? Data(contentsOf: url) {
            try? writeAtomicPrivate(raw, to: bak)
        } else {
            let fm = FileManager.default
            try? fm.removeItem(at: bak)
            try? fm.copyItem(at: url, to: bak)
        }
    }

    private static func writeAtomicPrivate(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        if Darwin.rename(tmp.path, url.path) != 0 {
            let err = errno
            try? fm.removeItem(at: tmp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
    }
}
