// SPDX-License-Identifier: GPL-3.0-only
//
// 同步 HTTP 客户端：对照 ContentRepository 里的 OkHttp 用法。
// 播放/仓库调用都发生在后台队列，这里用信号量阻塞等待是安全的。
//
import Foundation

struct HttpResponse {
    let status: Int
    let data: Data
    let headers: [String: String]

    var text: String { String(data: data, encoding: .utf8) ?? "" }
    var isSuccessful: Bool { (200..<300).contains(status) }
}

final class HttpClient {

    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        config.httpMaximumConnectionsPerHost = 8
        config.httpShouldUsePipelining = true
        config.httpAdditionalHeaders = nil
        session = URLSession(configuration: config)
    }

    /// 一份不共享连接池的客户端（取址门不想复用别的连接）
    func isolated() -> HttpClient { HttpClient() }

    func send(
        _ method: String,
        _ url: String,
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval? = nil
    ) throws -> HttpResponse {
        guard let parsed = URL(string: url), parsed.scheme != nil else {
            throw RepoError.badUrl(url)
        }
        var request = URLRequest(url: parsed)
        request.httpMethod = method
        request.httpBody = body
        if let timeout { request.timeoutInterval = timeout }
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        var result: (Data, HTTPURLResponse)?
        var failure: Error?
        let semaphore = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { data, response, error in
            if let error {
                failure = error
            } else if let http = response as? HTTPURLResponse {
                result = (data ?? Data(), http)
            } else {
                failure = RepoError.badResponse
            }
            semaphore.signal()
        }
        task.resume()
        semaphore.wait()

        if let failure { throw failure }
        guard let (data, http) = result else { throw RepoError.badResponse }

        var mapped: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            mapped["\(key)"] = "\(value)"
        }
        return HttpResponse(status: http.statusCode, data: data, headers: mapped)
    }

    func text(
        _ method: String,
        _ url: String,
        headers: [String: String] = [:],
        body: Data? = nil
    ) throws -> String {
        try send(method, url, headers: headers, body: body).text
    }

    func get(_ url: String, headers: [String: String] = [:]) throws -> String {
        try text("GET", url, headers: headers)
    }
}
