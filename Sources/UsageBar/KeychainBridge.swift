import Foundation
import Security
import Darwin

enum KeychainBridge {
    static let nonInteractiveTimeout: TimeInterval = 5.0
    static let interactiveTimeout: TimeInterval = 120.0

    static var isPackaged: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    // 缓存主应用自身的 Designated Requirement（不可变 CF 对象，static let 线程安全初始化一次）。
    private nonisolated(unsafe) static let cachedOwnRequirement: SecRequirement? = {
        var own: SecCode?
        var ownStatic: SecStaticCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own,
              SecCodeCopyStaticCode(own, [], &ownStatic) == errSecSuccess, let ownStatic,
              SecCodeCopyDesignatedRequirement(ownStatic, [], &requirement) == errSecSuccess else {
            return nil
        }
        return requirement
    }()

    static func perform(_ operation: String, query: [String: Any], data: Data? = nil,
                        interactive: Bool = false) -> (OSStatus, Data?) {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/TokenDeckKeychain")
        guard trustedHelper(helper) else { return (errSecCSReqFailed, nil) }
        var request: [String: Any] = ["operation": operation, "interactive": interactive]
        request["service"] = query[kSecAttrService as String]
        request["account"] = query[kSecAttrAccount as String]
        if let data { request["data"] = data.base64EncodedString() }
        guard let encoded = try? JSONSerialization.data(withJSONObject: request), encoded.count <= 65536 else {
            return (errSecParam, nil)
        }
        let timeout = interactive ? interactiveTimeout : nonInteractiveTimeout
        guard let result = runHelperProcess(executableURL: helper, inputData: encoded, timeout: timeout),
              !result.timedOut,
              result.terminationStatus == 0,
              let object = try? JSONSerialization.jsonObject(with: result.output) as? [String: Any],
              let status = object["status"] as? Int32 else {
            return (errSecInternalComponent, nil)
        }
        return (status, (object["data"] as? String).flatMap { Data(base64Encoded: $0) })
    }

    struct HelperRunResult: Sendable {
        let terminationStatus: Int32
        let output: Data
        let timedOut: Bool
    }

    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func set(_ newData: Data) {
            lock.lock()
            data = newData
            lock.unlock()
        }
        func get() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return data
        }
    }

    /// 带超时与并发管道读取的辅助进程执行器（防止 helper 异常挂起或管道满死锁）。
    static func runHelperProcess(
        executableURL: URL,
        arguments: [String] = [],
        inputData: Data,
        timeout: TimeInterval
    ) -> HelperRunResult? {
        let process = Process()
        let input = Pipe(), output = Pipe()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            try? input.fileHandleForWriting.close()
            return nil
        }

        let readGroup = DispatchGroup()
        let outputBox = OutputBox()
        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = output.fileHandleForReading.readDataToEndOfFile()
            outputBox.set(data)
            readGroup.leave()
        }

        do {
            if !inputData.isEmpty {
                try input.fileHandleForWriting.write(contentsOf: inputData)
            }
            try input.fileHandleForWriting.close()
        } catch {
            try? input.fileHandleForWriting.close()
            if process.isRunning {
                process.terminate()
                _ = exitSemaphore.wait(timeout: .now() + 0.5)
            }
            return nil
        }

        let waitResult = exitSemaphore.wait(timeout: .now() + max(0.05, timeout))
        if waitResult == .timedOut {
            if process.isRunning {
                process.terminate()
                if exitSemaphore.wait(timeout: .now() + 0.5) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    _ = exitSemaphore.wait(timeout: .now() + 0.5)
                }
            }
            return HelperRunResult(terminationStatus: -1, output: Data(), timedOut: true)
        }

        _ = readGroup.wait(timeout: .now() + 1.0)
        return HelperRunResult(
            terminationStatus: process.terminationStatus,
            output: outputBox.get(),
            timedOut: false
        )
    }

    private static func trustedHelper(_ url: URL) -> Bool {
        guard let requirement = cachedOwnRequirement else { return false }
        var helper: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &helper) == errSecSuccess,
              let helper else { return false }
        return SecStaticCodeCheckValidity(helper, [], requirement) == errSecSuccess
    }
}
