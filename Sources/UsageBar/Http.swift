import Foundation

// 极薄的 GET JSON 封装。返回 (解析后的 JSON, HTTP 状态码)。
// 使用隔离的 ephemeral session（无磁盘缓存/无共享 Cookie）；
// 网络层失败抛错；非 2xx 响应即使 body 非 JSON 也保留真实 HTTP 状态码交由调用方处理。
enum Http {
    static let timeout: TimeInterval = 12

    enum HttpError: Error { case network(String); case badPayload }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 2
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        return URLSession(configuration: config)
    }()

    static func getJSON(
        _ urlString: String,
        headers: [String: String],
        session: URLSession = Http.session
    ) async throws -> (Any, Int) {
        guard let url = URL(string: urlString) else { throw HttpError.network("URL 非法") }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "GET"
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw HttpError.network(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if let json = try? JSONSerialization.jsonObject(with: data) {
            return (json, status)
        }
        // 非 2xx 返回 HTML/纯文本/空体时保留真实状态码（如 401/403/429/502），不误报为解析失败。
        if status < 200 || status >= 300 {
            return ([String: Any](), status)
        }
        throw HttpError.badPayload
    }
}
