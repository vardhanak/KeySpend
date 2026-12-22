import Foundation

/// A fake LiteLLM gateway for end-to-end tests: routes by host + path,
/// records every request, never touches the network.
final class GatewayMock: URLProtocol, @unchecked Sendable {
    struct Reply { let status: Int; let body: String }
    nonisolated(unsafe) static var routes: [String: Reply] = [:]   // "host" + "/path" -> reply
    nonisolated(unsafe) static var log: [String] = []
    /// "host/path" -> whether that request carried an Authorization header.
    nonisolated(unsafe) static var sentKey: [String: Bool] = [:]
    static let lock = NSLock()

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GatewayMock.self]
        return URLSession(configuration: config)
    }

    static func set(_ host: String, _ path: String, _ status: Int, _ body: String) {
        lock.lock(); routes["\(host)\(path)"] = Reply(status: status, body: body); lock.unlock()
    }

    /// Paths requested on `host`, in order.
    static func calls(_ host: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return log.filter { $0.hasPrefix(host + "/") }.map { String($0.dropFirst(host.count)) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let key = "\(url.host ?? "")\(url.path)"
        Self.lock.lock()
        Self.log.append(key)
        Self.sentKey[key] = request.value(forHTTPHeaderField: "Authorization") != nil
        let reply = Self.routes[key] ?? Reply(status: 404, body: #"{"detail":"Not Found"}"#)
        Self.lock.unlock()
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
