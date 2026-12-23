import Foundation
import NIOCore

public enum Export {
    public static func curl(_ r: RequestData) -> String {
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        var parts = ["curl"]
        if r.method != "GET" { parts.append("-X \(WireText.isToken(r.method) && r.method.allSatisfy { $0.isLetter || $0 == "-" } ? r.method : q(r.method))") }
        parts.append(q(r.url))
        // Names HTTP does not allow are left out: curl would read "@name" as a file to send
        for h in r.headers where !["host", "content-length", "connection", "proxy-connection"].contains(h.name.lowercased()) && WireText.isToken(h.name) {
            parts.append("-H \(q("\(h.name): \(h.value)"))")
        }
        if BodyCodec.isEncoded(r.headers) { parts.append("--compressed") }
        if !r.body.isEmpty {
            if let s = String(data: r.body, encoding: .utf8) { parts.append("--data-raw \(q(s))") }
            else { parts.append("--data-binary @body.bin") }
        }
        return parts.joined(separator: " \\\n  ")
    }

    public static func rawRequest(_ r: RequestData) -> String {
        var s = "\(r.method) \(r.path) \(r.version)\r\n"
        if r.headers["Host"] == nil { s += "Host: \(r.authority)\r\n" }
        for h in r.headers { s += "\(h.name): \(h.value)\r\n" }
        s += "\r\n"
        return s + bodyText(r.body, headers: r.headers)
    }

    public static func rawResponse(_ r: ResponseData) -> String {
        var s = "\(r.version) \(r.statusCode) \(r.reason)\r\n"
        for h in r.headers { s += "\(h.name): \(h.value)\r\n" }
        s += "\r\n"
        return s + bodyText(r.body, headers: r.headers)
    }

    static func bodyText(_ body: Data, headers: [HTTPHeader]) -> String {
        let decoded = BodyCodec.decoded(body, headers: headers)
        if let s = String(data: decoded, encoding: .utf8) { return s }
        return "<\(decoded.count) bytes of binary data>"
    }

    /// HTTP Archive 1.2, readable by browsers' devtools, Charles, Proxyman and others.
    static let secretHeaders: Set<String> = ["authorization", "proxy-authorization", "cookie", "set-cookie", "x-api-key", "x-auth-token"]

    static let removed = "[removed by Snifix]"

    /// The usual ones, and any other header named like a token (X-Access-Token, Device-Secret, X-Session-Id…).
    static func isSecretHeader(_ name: String) -> Bool {
        let n = name.lowercased().replacingOccurrences(of: "_", with: "-")
        return secretHeaders.contains(n) || ["token", "secret", "password", "apikey", "api-key", "session", "signature",
                                             "credential", "authorization", "jwt"].contains { n.contains($0) }
    }

    /// Header value for an export: secrets blanked, token parameters taken out of addresses.
    static func safeValue(_ h: HTTPHeader) -> String {
        if isSecretHeader(h.name) { return removed }
        return ["location", "referer", "content-location"].contains(h.name.lowercased()) ? redactURL(h.value) : h.value
    }

    static func redact(_ headers: [HTTPHeader], _ on: Bool) -> [[String: String]] {
        headers.map { ["name": $0.name, "value": on ? safeValue($0) : $0.value] }
    }

    /// Narrower than for addresses: in JSON "code", "state" or "key" are ordinary fields.
    private static func isSecretField(_ name: String) -> Bool {
        let n = name.lowercased().replacingOccurrences(of: "-", with: "_")
        if ["jwt", "otp", "pin", "pwd", "pass", "cvv", "cvc", "cvv2", "auth", "authorization", "sid"].contains(n) { return true }
        return ["token", "secret", "password", "passwd", "apikey", "api_key", "credential", "signature", "session_id", "sessionid"]
            .contains { n.contains($0) }
    }

    /// JSON text with the values of token and password fields blanked; nil when there is nothing to hide or it is not JSON.
    static func redactJSON(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        var changed = false
        func clean(_ value: Any, secret: Bool) -> Any {
            if let o = value as? [String: Any] {
                return Dictionary(uniqueKeysWithValues: o.map { ($0.key, clean($0.value, secret: secret || isSecretField($0.key))) })
            }
            if let a = value as? [Any] { return a.map { clean($0, secret: secret) } }
            guard secret, !(value is NSNull) else { return value }
            changed = true
            return removed
        }
        let out = clean(json, secret: false)
        guard changed, let d = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: d, as: UTF8.self)
    }

    /// Query and form parameters that usually carry tokens or passwords (access_token, api_key, sig, password…).
    static func isSecretParameter(_ name: String) -> Bool {
        let n = name.lowercased().replacingOccurrences(of: "-", with: "_")
        if ["key", "sig", "code", "pwd", "pass", "jwt", "otp", "pin", "sid", "ticket", "state", "nonce"].contains(n) { return true }
        return ["token", "secret", "password", "passwd", "auth", "session", "signature", "apikey", "api_key",
                "credential", "private"].contains { n.contains($0) }
    }

    /// `a=1&token=xyz` → `a=1&token=[removed by Snifix]`, keeping names, order and the rest as they were.
    static func redactParameters(_ text: String) -> String {
        text.split(separator: "&", omittingEmptySubsequences: false).map { pair -> String in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0]).removingPercentEncoding ?? String(parts[0])
            guard parts.count == 2, isSecretParameter(name) else { return String(pair) }
            return "\(parts[0])=%5Bremoved%20by%20Snifix%5D"
        }.joined(separator: "&")
    }

    static func redactURL(_ url: String) -> String {
        guard let q = url.firstIndex(of: "?") else { return url }
        let end = url[q...].firstIndex(of: "#") ?? url.endIndex
        return String(url[...q]) + redactParameters(String(url[url.index(after: q)..<end])) + url[end...]
    }

    /// With `redactSecrets` the Authorization, Cookie and similar headers are blanked out,
    /// and so are token-like parameters in the URL, in form bodies and in JSON.
    static func postText(_ r: RequestData, _ redact: Bool) -> String {
        let text = String(decoding: r.body, as: UTF8.self)
        let form = (r.headers["Content-Type"] ?? "").lowercased().hasPrefix("application/x-www-form-urlencoded")
        guard redact else { return text }
        return form ? redactParameters(text) : redactJSON(BodyCodec.decoded(r.body, headers: r.headers)) ?? text
    }

    public static func har(_ flows: [FlowData], redactSecrets: Bool = false) -> Data {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let entries: [[String: Any]] = flows.filter { $0.request.method != "CONNECT" }.map { f in
            let r = f.request
            var entry: [String: Any] = [
                "startedDateTime": iso.string(from: f.startedAt),
                "time": (f.duration ?? 0) * 1000,
                "request": [
                    "method": r.method, "url": redactSecrets ? redactURL(r.url) : r.url, "httpVersion": "HTTP/1.1",
                    "headers": redact(r.headers, redactSecrets),
                    "queryString": r.queryItems.map {
                        ["name": $0.name, "value": redactSecrets && isSecretParameter($0.name) ? "[removed by Snifix]" : $0.value]
                    },
                    "cookies": [], "headersSize": -1, "bodySize": r.body.count,
                    "postData": ["mimeType": r.headers["Content-Type"] ?? "", "text": postText(r, redactSecrets)],
                ] as [String: Any],
                "cache": [:],
                "timings": ["send": 0, "wait": (f.duration ?? 0) * 1000, "receive": 0],
            ]
            if let res = f.response {
                let body = BodyCodec.decoded(res.body, headers: res.headers)
                let text = (redactSecrets ? redactJSON(body) : nil) ?? String(data: body, encoding: .utf8)
                var content: [String: Any] = ["size": body.count, "mimeType": res.headers["Content-Type"] ?? ""]
                if let text { content["text"] = text } else { content["text"] = body.base64EncodedString(); content["encoding"] = "base64" }
                entry["response"] = [
                    "status": res.statusCode, "statusText": res.reason, "httpVersion": res.version,
                    "headers": redact(res.headers, redactSecrets),
                    "cookies": [], "content": content, "redirectURL": res.headers["Location"].map { redactSecrets ? redactURL($0) : $0 } ?? "",
                    "headersSize": -1, "bodySize": res.body.count,
                ] as [String: Any]
            } else {
                entry["response"] = ["status": 0, "statusText": "", "httpVersion": "HTTP/1.1", "headers": [], "cookies": [],
                                     "content": ["size": 0, "mimeType": ""], "redirectURL": "", "headersSize": -1, "bodySize": -1] as [String: Any]
            }
            return entry
        }
        let har: [String: Any] = ["log": ["version": "1.2", "creator": ["name": "Snifix", "version": "1.0"], "entries": entries]]
        return (try? JSONSerialization.data(withJSONObject: har, options: [.prettyPrinted, .withoutEscapingSlashes])) ?? Data()
    }
}

extension ProxyEngine {
    /// Sends a request from Snifix itself (Repeat / Compose); it shows up as a new flow and goes through the rules.
    /// Returns the finished flow; `response` is set even when recording is paused.
    @discardableResult
    public func replay(_ request: RequestData) async -> (flow: FlowData?, response: ResponseData?) {
        let eventLoop = loopGroup.next()
        let client = ClientInfo(address: "127.0.0.1", port: 0, isLocal: true, appName: "Snifix", deviceName: "Mac")
        let recorder = makeRecorder(request: request, client: client, isSSL: request.scheme == "https")
        guard let pool = try? await eventLoop.submit({ UpstreamPool(eventLoop: eventLoop, engine: self) }).get() else { return (nil, nil) }
        let outcome = await process(request, recorder: recorder) { req in
            try await eventLoop.flatSubmit { pool.send(req) }.get()
        }
        eventLoop.execute { pool.closeAll() }
        var response: ResponseData?
        if case .respond(let r, _) = outcome { response = r }
        return (recorder?.snapshot, response)
    }
}

#if DEBUG
extension ProxyEngine {
    /// Used by snifix-selftest: one request as this computer or as another device; nil when it went through.
    public func sendForTest(_ request: RequestData, remoteClient: Bool) async -> String? {
        let eventLoop = loopGroup.next()
        guard let pool = try? await eventLoop.submit({ UpstreamPool(eventLoop: eventLoop, engine: self, remoteClient: remoteClient) }).get() else {
            return "no pool"
        }
        defer { eventLoop.execute { pool.closeAll() } }
        do {
            _ = try await eventLoop.flatSubmit { pool.send(request) }.get()
            return nil
        } catch {
            return ProxyErrors.describe(error)
        }
    }
}
#endif
