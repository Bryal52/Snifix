import Foundation

/// Hides card numbers and phone numbers in text that leaves Snifix (Copy for Jira).
public enum Masking {
    /// 13–19 digits with optional spaces or dashes that pass the Luhn check: keeps the first 4 and last 4 digits.
    private static let card = try! NSRegularExpression(pattern: #"(?<!\d)(?:\d[ \-]?){12,18}\d(?!\d)"#)
    /// "+" and 9–15 digits with optional separators: keeps "+", the first 3 digits (country code) and the last 2.
    private static let phone = try! NSRegularExpression(pattern: #"\+\d[\d \-()]{7,20}\d"#)
    /// JSON fields named like a phone ("phone", "phoneNumber", "tel", "mobile", "msisdn").
    private static let phoneField = try! NSRegularExpression(
        pattern: #""([A-Za-z_]*(?:phone|Phone|tel|Tel|mobile|Mobile|msisdn|Msisdn)[A-Za-z_]*)"\s*:\s*"([^"]+)""#)

    public static func mask(_ text: String) -> String {
        var out = replace(card, in: text) { match in
            let digits = match.filter(\.isNumber)
            guard (13...19).contains(digits.count), luhn(digits) else { return nil }
            return hideDigits(match, keepFirst: 4, keepLast: 4)
        }
        out = replace(phone, in: out) { match in
            let count = match.filter(\.isNumber).count
            guard (9...15).contains(count) else { return nil }
            return hideDigits(match, keepFirst: 3, keepLast: 2)
        }
        let ns = out as NSString
        var result = out
        for m in phoneField.matches(in: out, range: NSRange(location: 0, length: ns.length)).reversed() {
            let value = ns.substring(with: m.range(at: 2))
            guard value.filter(\.isNumber).count >= 7 else { continue }
            result = (result as NSString).replacingCharacters(in: m.range(at: 2), with: hideDigits(value, keepFirst: 3, keepLast: 2))
        }
        return result
    }

    private static func replace(_ re: NSRegularExpression, in text: String, _ change: (String) -> String?) -> String {
        let ns = text as NSString
        var result = text
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            if let new = change(ns.substring(with: m.range)) {
                result = (result as NSString).replacingCharacters(in: m.range, with: new)
            }
        }
        return result
    }

    /// Digits outside the kept ones become "*"; spaces, dashes, "+" and brackets stay.
    private static func hideDigits(_ s: String, keepFirst: Int, keepLast: Int) -> String {
        let total = s.filter(\.isNumber).count
        var seen = 0
        return String(s.map { c -> Character in
            guard c.isNumber else { return c }
            seen += 1
            return seen <= keepFirst || seen > total - keepLast ? c : "*"
        })
    }

    private static func luhn(_ digits: String) -> Bool {
        var sum = 0
        for (i, c) in digits.reversed().enumerated() {
            var d = c.wholeNumberValue ?? 0
            if i % 2 == 1 { d *= 2; if d > 9 { d -= 9 } }
            sum += d
        }
        return sum % 10 == 0
    }
}

/// "Copy for Jira": one request and its response in Jira wiki markup, ready for a bug report.
public enum JiraReport {
    static let bodyLimit = 20_000

    public static func text(_ flow: FlowData, mask: Bool) -> String {
        let r = flow.request
        var lines: [String] = []
        lines.append("*Request:* {{\(WireText.method(r.method)) \(WireText.path(r.url).replacingOccurrences(of: "{", with: "%7B").replacingOccurrences(of: "}", with: "%7D"))}}")
        if let res = flow.response {
            // The server writes the reason itself: only plain words, no Jira markup
            let reason = String(res.reason.filter { $0.isLetter || $0.isNumber || " -'.,".contains($0) })
            var status = "*Response:* \(res.statusCode) \(reason)"
            if let d = flow.duration { status += " · \(Int((d * 1000).rounded())) ms" }
            lines.append(status)
        } else if case .failed(let message) = flow.state {
            lines.append("*Response:* none — \(message)")
        }
        let time = ISO8601DateFormatter.string(from: flow.startedAt, timeZone: .current,
                                               formatOptions: [.withFullDate, .withFullTime, .withSpaceBetweenDateAndTime])
        lines.append("*Time:* \(time)")
        lines.append("")
        lines.append("*Request headers:*")
        lines.append(block(headers(r.headers), language: nil))
        if !r.body.isEmpty {
            lines.append("*Request body:*")
            lines.append(body(r.body, headers: r.headers))
        }
        if let res = flow.response {
            lines.append("*Response headers:*")
            lines.append(block(headers(res.headers), language: nil))
            if !res.body.isEmpty {
                lines.append("*Response body:*")
                lines.append(body(res.body, headers: res.headers))
            }
        }
        let text = lines.joined(separator: "\n")
        return mask ? Masking.mask(text) : text
    }

    /// Authorization, cookies and API keys never go into a report.
    private static func headers(_ list: [HTTPHeader]) -> String {
        list.map { h in "\(h.name): \(Export.safeValue(h))" }
            .joined(separator: "\n")
    }

    private static func body(_ data: Data, headers: [HTTPHeader]) -> String {
        let decoded = BodyCodec.decoded(data, headers: headers)
        guard var text = String(data: decoded, encoding: .utf8) else { return "_\(decoded.count) bytes of binary data_" }
        var language: String?
        if let json = try? JSONSerialization.jsonObject(with: decoded, options: [.fragmentsAllowed]),
           let pretty = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            text = String(decoding: pretty, as: UTF8.self)
            language = "json"
        }
        if text.count > bodyLimit { text = String(text.prefix(bodyLimit)) + "\n… (\(decoded.count) bytes, cut)" }
        return block(text, language: language)
    }

    private static func block(_ text: String, language: String?) -> String {
        // An invisible character after "{" keeps the text itself from closing the block and becoming Jira markup
        let safe = text.replacingOccurrences(of: "{code", with: "{\u{200B}code", options: .caseInsensitive)
            .replacingOccurrences(of: "{noformat", with: "{\u{200B}noformat", options: .caseInsensitive)
        return language.map { "{code:\($0)}\n\(safe)\n{code}" } ?? "{noformat}\n\(safe)\n{noformat}"
    }
}

/// "Check Responses": why a response looks wrong, for highlighting it in the list.
public enum ResponseCheck {
    public static func problem(_ flow: FlowData) -> String? {
        if case .failed(let message) = flow.state {
            if flow.response?.statusCode == 999 { return "999: \(message)" }
            return "Failed: \(message)"
        }
        guard let res = flow.response, flow.state == .completed else { return nil }
        if res.statusCode >= 500 { return "Server error \(res.statusCode)" }
        if res.statusCode >= 400 { return "Client error \(res.statusCode)" }
        let type = res.headers["Content-Type"]?.lowercased() ?? ""
        guard res.body.count <= 2_000_000 else { return nil }
        let decoded = BodyCodec.decoded(res.body, headers: res.headers)
        let looksJSON = type.contains("json")
        guard !decoded.isEmpty else { return looksJSON && res.statusCode == 200 ? "Empty body, but the type says JSON" : nil }
        guard let json = try? JSONSerialization.jsonObject(with: decoded, options: [.fragmentsAllowed]) else {
            return looksJSON ? "Body is not valid JSON" : nil
        }
        return errorField(in: json, depth: 0)
    }

    /// error / errors / success:false / ok:false / status:"error"… at the top level or one level down.
    private static func errorField(in json: Any, depth: Int) -> String? {
        guard let object = json as? [String: Any] else { return nil }
        for (key, value) in object {
            switch key.lowercased() {
            case "error", "errors", "errormessage", "error_message", "errorcode", "error_code":
                if !isEmpty(value) { return "“\(key)” in the response: \(short(value))" }
            case "success", "ok", "issuccess", "is_success":
                if let b = value as? Bool, !b { return "“\(key)”: false" }
            case "status", "result":
                if let s = value as? String, ["error", "fail", "failed", "failure"].contains(s.lowercased()) {
                    return "“\(key)”: \(s)"
                }
            default: break
            }
        }
        guard depth == 0 else { return nil }
        for value in object.values {
            if let found = errorField(in: value, depth: 1) { return found }
        }
        return nil
    }

    private static func isEmpty(_ value: Any) -> Bool {
        if value is NSNull { return true }
        if let s = value as? String { return s.isEmpty }
        if let a = value as? [Any] { return a.isEmpty }
        if let d = value as? [String: Any] { return d.isEmpty }
        if let b = value as? Bool { return !b }
        return false
    }

    private static func short(_ value: Any) -> String {
        let text: String
        if let s = value as? String { text = s }
        else if JSONSerialization.isValidJSONObject(value), let d = try? JSONSerialization.data(withJSONObject: value) { text = String(decoding: d, as: UTF8.self) }
        else { text = "\(value)" }
        return text.count > 80 ? String(text.prefix(79)) + "…" : text
    }
}
