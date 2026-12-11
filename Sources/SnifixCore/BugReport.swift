import Foundation

/// "Report a bug": a prefilled GitHub issue. Only what the person typed, versions and the top of the last
/// crash report go into it — never requests, tokens or device data.
public enum BugReport {
    public static let newIssue = "https://github.com/Bryal52/Snifix/issues/new"
    /// GitHub refuses very long addresses; Cyrillic text grows about six times when encoded.
    public static let maxURLLength = 7500

    /// Exception and the top frames of the crashed thread from a macOS .ips crash report.
    public static func crashSummary(fromIPS text: String, frames limit: Int = 12) -> String? {
        let parts = text.split(separator: "\n", maxSplits: 1)
        guard parts.count == 2,
              let body = try? JSONSerialization.jsonObject(with: Data(parts[1].utf8)) as? [String: Any] else { return nil }
        var lines: [String] = []
        if let e = body["exception"] as? [String: Any] {
            lines.append([e["type"], e["signal"], e["subtype"]].compactMap { $0 as? String }.joined(separator: " · "))
        }
        let images = (body["usedImages"] as? [[String: Any]]) ?? []
        let threads = (body["threads"] as? [[String: Any]]) ?? []
        let index = body["faultingThread"] as? Int ?? 0
        if threads.indices.contains(index), let frames = threads[index]["frames"] as? [[String: Any]] {
            for frame in frames.prefix(limit) {
                let image = (frame["imageIndex"] as? Int).flatMap { images.indices.contains($0) ? images[$0]["name"] as? String : nil } ?? "?"
                let symbol = frame["symbol"] as? String ?? "?"
                lines.append("\(image)  \(symbol)")
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// The newest crash report of the app in `directory` (~/Library/Logs/DiagnosticReports), if any.
    public static func latestCrash(in directory: URL, app: String = "Snifix") -> (date: Date, summary: String)? {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return nil }
        let reports = names.filter { $0.hasPrefix(app + "-") && $0.hasSuffix(".ips") }.compactMap { name -> (URL, Date)? in
            let url = directory.appendingPathComponent(name)
            guard let date = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else { return nil }
            return (url, date)
        }
        guard let (url, date) = reports.max(by: { $0.1 < $1.1 }),
              let text = try? String(contentsOf: url, encoding: .utf8),
              let summary = crashSummary(fromIPS: text) else { return nil }
        return (date, summary)
    }

    /// The new-issue address with title, body and the "bug" label; shortened to fit `maxURLLength`.
    public static func issueURL(description: String, steps: String, environment: String?,
                                crash: (date: Date, summary: String)?) -> URL {
        let what = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = what.split(separator: "\n").first.map(String.init) ?? "Bug report"
        let title = firstLine.count > 80 ? String(firstLine.prefix(79)) + "…" : firstLine
        var crashLines = crash.map { $0.summary.split(separator: "\n").map(String.init) } ?? []
        var text = what

        func make() -> URL {
            var body = "### What happened\n\(text)\n"
            let s = steps.trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { body += "\n### Steps to repeat\n\(s)\n" }
            if let environment { body += "\n### Environment\n\(environment)\n" }
            if let crash, !crashLines.isEmpty {
                let when = ISO8601DateFormatter().string(from: crash.date)
                body += "\n### Last crash (\(when))\n```\n\(crashLines.joined(separator: "\n"))\n```\n"
            }
            var c = URLComponents(string: newIssue)!
            c.queryItems = [URLQueryItem(name: "title", value: title), URLQueryItem(name: "labels", value: "bug"),
                            URLQueryItem(name: "body", value: body)]
            return c.url!
        }

        var url = make()
        // Too long: fewer crash frames first, then a shorter description
        while url.absoluteString.count > maxURLLength && crashLines.count > 1 {
            crashLines.removeLast()
            url = make()
        }
        while url.absoluteString.count > maxURLLength && text.count > 40 {
            text = String(text.prefix(text.count * 3 / 4)) + "…"
            url = make()
        }
        return url
    }
}
