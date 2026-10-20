import Foundation

/// The minimal HTTP/1.1 the MCP endpoint needs: bytes → request and response →
/// bytes, as pure functions (the listener lives in `MCPServer`). One request per
/// connection, answered with `Connection: close` — every MCP call is its own
/// POST anyway, so keep-alive and pipelining would buy nothing.
enum MCPHTTP {
    /// No tool takes arguments anywhere near this; a bigger body is junk.
    static let maxBodyBytes = 4 * 1024 * 1024

    struct Request {
        var method: String
        var path: String
        /// Header names are lowercased.
        var headers: [String: String]
        var body: Data

        func header(_ name: String) -> String? { headers[name.lowercased()] }
    }

    enum ParseResult {
        /// Headers not complete yet, or the body is short of Content-Length: keep reading.
        case incomplete
        case complete(Request)
        /// Answer with this status and close.
        case invalid(status: Int, message: String)
    }

    private static let headerEnd = Data("\r\n\r\n".utf8)

    static func parse(_ buffer: Data) -> ParseResult {
        guard let r = buffer.range(of: headerEnd) else {
            return buffer.count > 65_536 ? .invalid(status: 431, message: "request header too large") : .incomplete
        }
        guard let head = String(data: buffer[buffer.startIndex..<r.lowerBound], encoding: .utf8) else {
            return .invalid(status: 400, message: "request head is not UTF-8")
        }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst()
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return .invalid(status: 400, message: "bad request line") }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        if let te = headers["transfer-encoding"], te.lowercased().contains("chunked") {
            return .invalid(status: 411, message: "chunked request bodies are not supported; send Content-Length")
        }
        var length = 0
        if let cl = headers["content-length"] {
            guard let n = Int(cl), n >= 0 else { return .invalid(status: 400, message: "bad Content-Length") }
            length = n
        }
        if length > maxBodyBytes { return .invalid(status: 413, message: "request body too large") }
        let bodyStart = r.upperBound
        guard buffer.endIndex - bodyStart >= length else { return .incomplete }
        let body = Data(buffer[bodyStart..<(bodyStart + length)])
        // The query string carries nothing for us; drop it.
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        return .complete(Request(method: method, path: path, headers: headers, body: body))
    }

    // MARK: - Responses

    struct Response {
        var status: Int
        var headers: [(String, String)] = []
        var body = Data()

        static func json(_ status: Int, _ obj: Any, extra: [(String, String)] = []) -> Response {
            Response(status: status, headers: [("Content-Type", "application/json")] + extra, body: MCPJSON.data(obj))
        }
        static func text(_ status: Int, _ s: String, extra: [(String, String)] = []) -> Response {
            Response(status: status, headers: [("Content-Type", "text/plain; charset=utf-8")] + extra, body: Data(s.utf8))
        }
        static func empty(_ status: Int) -> Response { Response(status: status) }
    }

    static func serialize(_ r: Response) -> Data {
        var head = "HTTP/1.1 \(r.status) \(reason(r.status))\r\n"
        for (k, v) in r.headers { head += "\(k): \(v)\r\n" }
        head += "Content-Length: \(r.body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(r.body)
        return out
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 411: return "Length Required"
        case 413: return "Payload Too Large"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        default: return "Status"
        }
    }

    // MARK: - Checks

    /// The `Origin` check the protocol asks for, against DNS rebinding from a
    /// browser. No Origin = a command-line client: allowed. With one, the page
    /// must be on this Mac. Ports aren't compared — the threat is other sites,
    /// not other ports.
    static func originAllowed(_ origin: String?) -> Bool {
        guard let origin, !origin.isEmpty else { return true }
        guard origin != "null", let host = URL(string: origin)?.host?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }

    /// The xxx of `Authorization: Bearer xxx`; nil when absent or not Bearer.
    static func bearer(_ headers: [String: String]) -> String? {
        guard let v = headers["authorization"] else { return nil }
        let parts = v.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        return String(parts[1]).trimmingCharacters(in: .whitespaces)
    }

    /// Compare without an early exit, so timing says nothing about the token.
    static func tokenMatches(_ presented: String?, expected: String) -> Bool {
        guard let presented else { return false }
        let a = Array(presented.utf8), b = Array(expected.utf8)
        var diff = a.count ^ b.count
        for i in 0..<min(a.count, b.count) { diff |= Int(a[i] ^ b[i]) }
        return diff == 0
    }
}
