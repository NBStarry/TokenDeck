import Foundation

// 读取 / 落地 config.json。位置:~/.config/usage-bar/config.json。
// 文件不存在时写入默认配置,方便用户后续编辑。
enum AppConfigStore {
    static var configURL: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/usage-bar", isDirectory: true)
        return dir.appendingPathComponent("config.json")
    }

    static func load() -> AppConfig {
        let url = configURL
        if let data = try? Data(contentsOf: url),
           var cfg = try? JSONDecoder().decode(AppConfig.self, from: data) {
            addPhanthyIfNeeded(&cfg)
            return cfg
        }
        // 不存在或解析失败:写默认配置并返回。
        var def = AppConfig.default
        addPhanthyIfNeeded(&def)
        writeDefaultIfNeeded(def)
        return def
    }

    static func addPhanthyIfNeeded(_ config: inout AppConfig) {
        guard !config.services.contains(where: { $0.id == "phanthy-code" || $0.fetcher == .phanthyCode }) else { return }
        config.services.append(ServiceConfig(id: "phanthy-code", title: "Phanthy Code", accent: "#7C5CFC",
                                             category: .apiUsage, fetcher: .phanthyCode))
    }

    static func save(_ cfg: AppConfig) throws {
        let url = configURL
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        let data = try enc.encode(cfg)
        try data.write(to: url, options: .atomic)
    }

    private static func writeDefaultIfNeeded(_ cfg: AppConfig) {
        let url = configURL
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try? save(cfg)
    }
}
