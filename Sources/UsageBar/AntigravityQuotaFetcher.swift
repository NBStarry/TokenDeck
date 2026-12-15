import Foundation
import Darwin

/// 单个 Antigravity 额度窗口（入口已剥离所有账号/邮箱字段）。
struct AntigravityPoolBucket: Sendable, Equatable {
    let remainingPercent: Double   // 剩余百分比 0...100（已清洗非有限值）
    let resetAt: Date?
}

/// 单个 Antigravity 池（gemini 或 claude）的额度。
struct AntigravityPoolSnapshot: Sendable, Equatable {
    let groupKey: String           // "gemini" | "claude"
    let fiveHour: AntigravityPoolBucket?
    let weekly: AntigravityPoolBucket?

    var isEmpty: Bool { fiveHour == nil && weekly == nil }
}

/// 只保留两池的额度与时间，不缓存 CLI 原文。
struct AntigravityLocalSnapshot: Sendable, Equatable {
    let observedAt: Date?
    var isStale: Bool
    let gemini: AntigravityPoolSnapshot?
    let claude: AntigravityPoolSnapshot?
}

enum AntigravityLoadResult: Sendable, Equatable {
    case missingCLI
    case failure(String)
    case loaded(AntigravityLocalSnapshot)

    static let cancelled = Self.failure("agy usage 已取消")
}

actor AntigravityQuotaClient {
    static let shared = AntigravityQuotaClient {
        // 直接通过 fetcher 工厂取数的 XCTest 也必须显式注入模拟执行器。
        guard NSClassFromString("XCTestCase") == nil else { return .missingCLI }
        return await AntigravityQuotaFetcher.run(executableURL: AntigravityQuotaFetcher.findExecutable())
    }

    private let ttl: Duration
    private let run: @Sendable () async -> AntigravityLoadResult
    private var cached: (snapshot: AntigravityLocalSnapshot, expires: ContinuousClock.Instant)?
    private var inFlight: Task<AntigravityLoadResult, Never>?
    private var waiters: Set<UUID> = []

    init(ttl: Duration = .seconds(15), run: @escaping @Sendable () async -> AntigravityLoadResult) {
        self.ttl = ttl
        self.run = run
    }

    func load(forceRefresh: Bool = false) async -> AntigravityLoadResult {
        guard !Task.isCancelled else { return .cancelled }
        if !forceRefresh, let cached, cached.expires > .now { return .loaded(cached.snapshot) }

        // 强刷跳过已完成的缓存，但仍加入正在进行的同一请求。
        cached = nil
        let task = inFlight ?? Task { await run() }
        inFlight = task
        let id = UUID()
        waiters.insert(id)
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        if inFlight == task {
            inFlight = nil
            waiters.removeAll()
            if case .loaded(let snapshot) = result {
                cached = (snapshot, .now + ttl)
            }
        }
        return Task.isCancelled ? .cancelled : result
    }

    private func cancelWaiter(_ id: UUID) {
        guard waiters.remove(id) != nil, waiters.isEmpty else { return }
        inFlight?.cancel()
        inFlight = nil
    }
}

struct AntigravityQuotaFetcher: UsageFetcher, Sendable {
    static let geminiServiceID = "antigravity-gemini"
    static let claudeServiceID = "antigravity-claude"
    static let missingNotice = "未检测到 agy CLI（安装并登录 Antigravity CLI 后自动获取）"

    let serviceID: String
    private let client: AntigravityQuotaClient

    init(serviceID: String, client: AntigravityQuotaClient = .shared) {
        self.serviceID = serviceID
        self.client = client
    }

    static func findExecutable(
        path: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        let directories = path.split(separator: ":").filter { $0.hasPrefix("/") }.map(String.init)
            + [home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin",
               home.appendingPathComponent(".gemini/antigravity/bin").path]
        let fm = FileManager.default
        for directory in directories {
            let url = URL(fileURLWithPath: directory).appendingPathComponent("agy")
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue,
               fm.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    static func groupKey(for serviceID: String) -> String? {
        switch serviceID {
        case geminiServiceID: return "gemini"
        case claudeServiceID: return "claude"
        default: return nil
        }
    }

    func fetch() async -> FetchOutcome {
        Self.outcome(for: serviceID, from: await client.load())
    }

    static func outcome(for serviceID: String, from result: AntigravityLoadResult) -> FetchOutcome {
        guard let targetGroup = Self.groupKey(for: serviceID) else {
            return .failure("未知 Antigravity 服务标识")
        }
        switch result {
        case .missingCLI:
            return .success(Usage(neutralNotice: missingNotice))
        case .failure(let reason):
            return .failure(reason)
        case .loaded(let snapshot):
            let pool = targetGroup == "gemini" ? snapshot.gemini : snapshot.claude
            guard let pool, !pool.isEmpty else {
                return .success(Usage(observedAt: snapshot.observedAt, neutralNotice: "agy 暂未返回该池额度"))
            }
            return .success(makeUsage(pool: pool, snapshot: snapshot))
        }
    }

    static func run(executableURL: URL?, timeout: TimeInterval = 20) async -> AntigravityLoadResult {
        guard let executableURL else { return .missingCLI }
        guard !Task.isCancelled else { return .cancelled }
        let process = Process()
        let output = Pipe(), errors = Pipe()
        process.executableURL = executableURL
        process.arguments = ["usage", "--json"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return .failure("无法启动 agy CLI") }

        async let stdout = drain(output.fileHandleForReading, process: process)
        async let stderr = drain(errors.fileHandleForReading, process: process)
        let timedOut = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    let expired = finished.wait(timeout: .now() + timeout) == .timedOut
                    if process.isRunning {
                        let pid = process.processIdentifier
                        // 只有 CLI 自成进程组时才终止整组，不能波及宿主进程组。
                        let target = getpgid(pid) == pid ? -pid : pid
                        kill(target, SIGTERM)
                        _ = finished.wait(timeout: .now() + 0.5)
                        if process.isRunning { kill(target, SIGKILL) }
                        process.waitUntilExit()
                    }
                    continuation.resume(returning: expired)
                }
            }
        } onCancel: { finished.signal() }
        guard !Task.isCancelled else { return .cancelled }
        guard !timedOut else { return .failure("agy usage 请求超时，请稍后重试") }
        return await parseSnapshot(data: stdout, stderr: stderr, exitCode: process.terminationStatus)
    }

    // 两条管道并行排空；限制内存占用，即使超过上限也不能停读而阻塞子进程。
    private static func drain(_ handle: FileHandle, process: Process) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                var data = Data()
                var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
                while true {
                    // CLI 退出后，继承写端的后台进程不能让我们无限等待 EOF。
                    let ready = poll(&descriptor, 1, 200)
                    if ready < 0 && errno == EINTR { continue }
                    if ready == 0 && process.isRunning { continue }
                    guard ready > 0, let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty else { break }
                    data.append(chunk.prefix(1_048_576 - data.count))
                    if data.count == 1_048_576 && !process.isRunning { break }
                }
                continuation.resume(returning: data)
            }
        }
    }

    static func parseSnapshot(data: Data, stderr: Data = Data(), exitCode: Int32 = 0,
                              now: Date = Date()) -> AntigravityLoadResult {
        func failure(_ message: String) -> AntigravityLoadResult {
            let text = (String(decoding: stderr, as: UTF8.self) + " " + String(decoding: data, as: UTF8.self)).lowercased()
            if ["login", "log in", "not logged in", "unauthenticated", "unauthorized", "authentication required", "未登录"].contains(where: text.contains) {
                return .failure("Antigravity 未登录，请先运行 agy login")
            }
            return .failure(message)
        }
        let malformed = "agy usage 返回的额度数据格式异常"
        guard exitCode == 0, let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              raw["status"] as? String == "SUCCESS" else {
            return failure("agy usage 请求失败，请稍后重试")
        }
        guard let command = raw["command"] as? [String: Any],
              let payload = command["data"] as? [String: Any],
              let groups = payload["groups"] as? [[String: Any]] else {
            return failure(malformed)
        }

        var fiveHourByGroup: [String: AntigravityPoolBucket] = [:]
        var weeklyByGroup: [String: AntigravityPoolBucket] = [:]
        for group in groups {
            let name = (group["name"] as? String)?.lowercased() ?? ""
            guard let buckets = group["buckets"] as? [[String: Any]] else { continue }
            for bucket in buckets {
                let id = (bucket["id"] as? String)?.lowercased() ?? ""
                let key: String
                if id.hasPrefix("gemini") { key = "gemini" }
                else if id.hasPrefix("3p") || id.hasPrefix("claude") { key = "claude" }
                else if name.contains("gemini") { key = "gemini" }
                else if name.contains("claude") { key = "claude" }
                else { continue }

                let remaining = finiteNumber(bucket["remaining_fraction"]).map { min(1, max(0, $0)) * 100 }
                    ?? finiteNumber(bucket["remaining_percent"]).map(clampPercent)
                guard let remaining else { continue }
                let parsed = AntigravityPoolBucket(remainingPercent: remaining,
                                                   resetAt: QuotaRouter.parseISO(bucket["reset_time"] as? String))
                let window = (bucket["window"] as? String)?.lowercased()
                switch window {
                case "5h": fiveHourByGroup[key] = parsed
                case "weekly": weeklyByGroup[key] = parsed
                default:
                    if id.hasSuffix("-5h") { fiveHourByGroup[key] = parsed }
                    if id.hasSuffix("-weekly") { weeklyByGroup[key] = parsed }
                }
            }
        }

        let geminiPool = buildPool(groupKey: "gemini", fiveHour: fiveHourByGroup["gemini"], weekly: weeklyByGroup["gemini"])
        let claudePool = buildPool(groupKey: "claude", fiveHour: fiveHourByGroup["claude"], weekly: weeklyByGroup["claude"])
        guard geminiPool != nil || claudePool != nil else { return failure(malformed) }
        return .loaded(AntigravityLocalSnapshot(
            observedAt: now,
            isStale: false,
            gemini: geminiPool,
            claude: claudePool
        ))
    }

    private static func makeUsage(
        pool: AntigravityPoolSnapshot,
        snapshot: AntigravityLocalSnapshot
    ) -> Usage {
        var windows: [UsageWindow] = []
        if let fh = pool.fiveHour {
            let usedPct: Double
            if fh.resetAt == nil && fh.remainingPercent >= 99.5 {
                // 5h 未启动态：契约要求 pct == 0 && resetAt == nil
                usedPct = 0
            } else {
                usedPct = clampPercent((100.0 - fh.remainingPercent).rounded())
            }
            windows.append(UsageWindow(
                label: WindowKind.fiveHour.displayLabel,
                pct: usedPct,
                resetAt: fh.resetAt,
                kind: .fiveHour
            ))
        }
        if let wk = pool.weekly {
            let usedPct = clampPercent((100.0 - wk.remainingPercent).rounded())
            windows.append(UsageWindow(
                label: WindowKind.weekly.displayLabel,
                pct: usedPct,
                resetAt: wk.resetAt,
                kind: .weekly
            ))
        }
        return Usage(windows: windows, observedAt: snapshot.observedAt)
    }

    private static func buildPool(
        groupKey: String,
        fiveHour: AntigravityPoolBucket?,
        weekly: AntigravityPoolBucket?
    ) -> AntigravityPoolSnapshot? {
        guard fiveHour != nil || weekly != nil else { return nil }
        return AntigravityPoolSnapshot(groupKey: groupKey, fiveHour: fiveHour, weekly: weekly)
    }

    private static func clampPercent(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(100.0, max(0.0, value))
    }

    private static func finiteNumber(_ value: Any?) -> Double? {
        guard let value, !(value is NSNull) else { return nil }
        if let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
            return nil
        }
        let num: Double?
        switch value {
        case let d as Double: num = d
        case let i as Int: num = Double(i)
        case let n as NSNumber: num = n.doubleValue
        case let s as String: num = Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default: num = nil
        }
        guard let num, num.isFinite else { return nil }
        return num
    }
}
