import Foundation

struct CodexHTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
    static let maximumBytes = 24_576
    static func parse(_ data: Data, port: UInt16 = 19826) throws -> Self? {
        guard data.count <= maximumBytes else { throw CodexError.denied }
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)) else {
            if data.count > 8192 { throw CodexError.denied }; return nil
        }
        guard separator.lowerBound <= 8192, let head = String(data: data[..<separator.lowerBound], encoding: .utf8) else { throw CodexError.denied }
        var lines = head.components(separatedBy: "\r\n")
        let request = lines.removeFirst().split(separator: " ").map(String.init)
        guard request.count == 3, request[2] == "HTTP/1.1", ["GET", "POST", "OPTIONS"].contains(request[0]),
              ["/codex/status", "/codex/pair", "/codex/generate", "/codex/cancel"].contains(request[1]) else { throw CodexError.denied }
        var headers: [String: String] = [:]
        for line in lines {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { throw CodexError.denied }
            let name = parts[0].lowercased(), value = parts[1].trimmingCharacters(in: .whitespaces)
            guard headers[name] == nil, !name.isEmpty else { throw CodexError.denied }
            headers[name] = value
        }
        guard headers["transfer-encoding"] == nil,
              let host = headers["host"], ["127.0.0.1:\(port)", "localhost:\(port)"].contains(host),
              let length = Int(headers["content-length"] ?? "0"), length >= 0, length <= 16_384 else { throw CodexError.denied }
        let count = data.count - separator.upperBound
        if count < length { return nil }
        guard count == length else { throw CodexError.denied }
        if request[0] == "POST" { guard headers["content-type"]?.lowercased() == "application/json" else { throw CodexError.denied } }
        return Self(method: request[0], path: request[1], headers: headers, body: Data(data[separator.upperBound...]))
    }
    static func allowedOrigin(_ origin: String, environment: StudioEnvironment) -> Bool {
        if environment == .production { return origin == "https://kakitv.com" || origin == "https://www.kakitv.com" }
        return ["http://localhost:5173", "http://127.0.0.1:5173"].contains(origin)
    }
    static func response(status: Int, origin: String?, body: Data) -> Data {
        var lines = ["HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")", "Content-Type: application/json", "Cache-Control: no-store", "Connection: close", "Content-Length: \(body.count)"]
        if let origin, !origin.contains("\r"), !origin.contains("\n") {
            lines += ["Access-Control-Allow-Origin: " + origin, "Vary: Origin", "Access-Control-Allow-Methods: GET, POST, OPTIONS", "Access-Control-Allow-Headers: Authorization, Content-Type", "Access-Control-Allow-Private-Network: true"]
        }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body
    }
}
