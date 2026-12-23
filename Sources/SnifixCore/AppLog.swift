import Foundation
import Crypto

/// Snifix's own log, encrypted on disk: one file a day, every line sealed on its own (AES-256-GCM), so lines written
/// just before a crash survive. Never put addresses, headers, bodies, tokens, device or rule names into it.
public final class AppLog: @unchecked Sendable {
    public struct Day: Sendable {
        public let name: String
        public let lines: [String]
        /// Lines the key does not open: a replaced certificate or a line cut off by a crash.
        public let unreadable: Int
    }

    private static let end = "— Snifix quit normally"
    private static let maxFileBytes = 5_000_000

    private let directory: URL
    private let key: SymmetricKey
    private let lock = NSLock()
    private var handle: FileHandle?
    private var day = ""
    private var written = 0
    private var closed = false
    private let clock: @Sendable () -> Date
    /// The previous run left no farewell line: it crashed, was killed or the Mac lost power.
    public private(set) var previousRunCrashed = false

    public init(directory: URL, key: SymmetricKey, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.key = key
        self.clock = clock
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let last = files().last { previousRunCrashed = !endsNormally(last) }
        lock.withLock { openFile(for: Self.stamp(clock(), "yyyy-MM-dd")) }
    }

    /// Written before this returns, so nothing is lost if the app dies on the next line.
    public func write(_ text: String) {
        lock.withLock {
            guard !closed else { return }
            append(text)
        }
    }

    /// Marks a normal exit; later lines are ignored.
    public func finish() {
        lock.withLock {
            guard !closed else { return }
            append(Self.end, always: true)
            closed = true
            try? handle?.close()
            handle = nil
        }
    }

    /// Deletes every log file and stops writing (the certificate, and the key with it, is being removed).
    public func destroy() {
        lock.withLock {
            closed = true
            try? handle?.close()
            handle = nil
            for f in files() { try? FileManager.default.removeItem(at: f) }
        }
    }

    /// Decrypted lines, oldest day first. Only for showing on screen: the text is never written to disk.
    public func read() -> [Day] {
        lock.withLock {
            files().map { url in
                var lines: [String] = [], bad = 0
                for raw in rawLines(url) {
                    if let text = open(raw, url) { lines.append(text) } else { bad += 1 }
                }
                return Day(name: Self.date(of: url), lines: lines, unreadable: bad)
            }
        }
    }

    // MARK: - Files (called with the lock held, except from init)

    private func append(_ text: String, always: Bool = false) {
        let now = clock()
        let today = Self.stamp(now, "yyyy-MM-dd")
        if today != day { openFile(for: today) }
        guard always || written < Self.maxFileBytes, let handle else { return }
        // One event is one line, whatever an error message holds
        let line = Self.stamp(now, "HH:mm:ss.SSS") + "  " + text.replacingOccurrences(of: "\n", with: " ")
        guard let box = try? AES.GCM.seal(Data(line.utf8), using: key, authenticating: Data(day.utf8)).combined else { return }
        let data = Data((box.base64EncodedString() + "\n").utf8)
        guard (try? handle.write(contentsOf: data)) != nil else { return }
        written += data.count
    }

    private func openFile(for newDay: String) {
        try? handle?.close()
        day = newDay
        let fm = FileManager.default
        let url = directory.appendingPathComponent("snifix-\(newDay).log.enc")
        cleanUp(keeping: url)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        handle = try? FileHandle(forWritingTo: url)
        written = Int((try? handle?.seekToEnd()) ?? 0)
        // A crash can cut the last line short: start on a new one
        if written > 0 { try? handle?.write(contentsOf: Data("\n".utf8)) }
    }

    /// Only today's file stays, plus the one before it when that run did not end normally: it explains the crash.
    private func cleanUp(keeping today: URL) {
        let old = files().filter { $0.lastPathComponent != today.lastPathComponent }
        for f in old where !(f == old.last && !endsNormally(f)) { try? FileManager.default.removeItem(at: f) }
    }

    private func files() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasPrefix("snifix-") && $0.hasSuffix(".log.enc") }
            .sorted().map { directory.appendingPathComponent($0) }
    }

    private func rawLines(_ url: URL) -> [Substring] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n")
    }

    private func open(_ raw: Substring, _ url: URL) -> String? {
        guard let data = Data(base64Encoded: String(raw)), let box = try? AES.GCM.SealedBox(combined: data),
              let plain = try? AES.GCM.open(box, using: key, authenticating: Data(Self.date(of: url).utf8)) else { return nil }
        return String(decoding: plain, as: UTF8.self)
    }

    /// An empty file is a run that wrote nothing; it explains no crash.
    private func endsNormally(_ url: URL) -> Bool {
        guard let last = rawLines(url).last else { return true }
        return open(last, url)?.hasSuffix(Self.end) ?? false
    }

    private static func date(of url: URL) -> String {
        String(url.lastPathComponent.dropFirst("snifix-".count).dropLast(".log.enc".count))
    }

    private static func stamp(_ date: Date, _ format: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        return f.string(from: date)
    }
}
