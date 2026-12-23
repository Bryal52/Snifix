import Foundation
import SwiftUI
import AppKit
import SnifixCore

/// One line of the request list; precomputed so the table stays fast with many thousands of rows.
struct FlowRow: Identifiable, Hashable {
    let id: Int
    var method: String
    var url: String
    var host: String
    var path: String
    var statusCode: Int
    var statusText: String
    var deviceName: String
    /// Groups the requests of one device: "Mac", the phone's IP, or "USB" for Android through adb.
    var deviceKey: String
    var startedAt: Date
    var duration: Double
    var requestSize: Int
    var responseSize: Int
    var isSSL: Bool
    var category: ContentCategory
    var isFailed: Bool
    var isPaused: Bool
    var isTunnel: Bool
    var isWebSocket: Bool
    var starred: Bool
    var note: String
    var isActive: Bool
    var ruleNames: String
    var errorText: String
    /// "h2", "h1" or "h2→h1" when the client and the server use different versions.
    var protocolName: String
    /// Lowercased text the search field looks in, so typing does not rebuild it for every row.
    let searchText: String

    init(_ f: FlowData) {
        id = f.id
        starred = f.starred == true
        note = f.note ?? ""
        method = f.request.method
        url = f.request.method == "CONNECT" ? "\(f.request.host):\(f.request.port)" : f.request.url
        host = f.request.host
        path = f.request.path
        statusCode = f.response?.statusCode ?? 0
        startedAt = f.startedAt
        duration = f.duration ?? -1
        requestSize = f.request.body.count
        responseSize = f.isWebSocket || f.state == .tunnel ? f.tunnelBytesDown + f.webSocketMessages.reduce(0) { $0 + $1.payload.count }
            : (f.response?.body.count ?? 0)
        isSSL = f.isSSL
        category = ContentCategory.of(request: f.request, response: f.response)
        deviceName = f.client.deviceName ?? (f.client.isLocal ? "Mac" : "Device")
        deviceKey = f.client.isLocal ? "Mac" : f.client.address
        isWebSocket = f.isWebSocket
        ruleNames = f.matchedRules.joined(separator: ", ")
        let short = { (v: String) in v.hasPrefix("HTTP/2") ? "h2" : "h1" }
        let client = short(f.request.version)
        let server = f.response.map { short($0.version) } ?? client
        protocolName = f.request.method == "CONNECT" ? "tcp" : f.isWebSocket ? "ws" : client == server ? client : "\(client)→\(server)"
        errorText = ""
        isFailed = false; isPaused = false; isTunnel = false; isActive = false
        switch f.state {
        case .failed(let m): isFailed = true; errorText = m; statusText = statusCode == 999 ? "999" : "Error"
        case .paused: isPaused = true; statusText = "Paused"
        case .tunnel: isTunnel = true; statusText = f.completedAt == nil ? "Tunnel" : "Tunnel closed"
        case .active: isActive = true; statusText = f.isWebSocket && f.response != nil ? "WebSocket" : "…"
        case .completed: statusText = f.response.map { "\($0.statusCode)" } ?? "—"
        }
        if f.isWebSocket && f.response?.statusCode == 101 { statusText = f.completedAt == nil ? "WebSocket" : "WS closed" }
        searchText = "\(method) \(url) \(statusCode) \(note)".lowercased()
    }
}

enum SidebarItem: Hashable {
    case all, pinned
    case device(String)
    case deviceHost(String, String)
    case host(String)
}

enum SidebarSort: String, CaseIterable, Identifiable {
    case name = "By Name", count = "By Count", recent = "By Activity"
    var id: String { rawValue }
}

struct SidebarLeaf: Identifiable, Hashable {
    var id: String { name }
    var name: String
    var count: Int
    var last: Date
}

/// Icon the user picked for a device.
enum DeviceIcon: String, Codable, CaseIterable, Identifiable {
    case auto, apple, android, laptop, server, iphone, ipad, desktop, network
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "Automatic"
        case .apple: return "Apple"
        case .android: return "Android"
        case .laptop: return "Laptop"
        case .server: return "Server"
        case .iphone: return "iPhone"
        case .ipad: return "iPad"
        case .desktop: return "Desktop"
        case .network: return "Network"
        }
    }
    /// SF Symbol; Android is drawn separately (there is no system symbol for it).
    var symbol: String? {
        switch self {
        case .auto, .android: return nil
        case .apple: return "apple.logo"
        case .laptop: return "laptopcomputer"
        case .server: return "server.rack"
        case .iphone: return "iphone"
        case .ipad: return "ipad"
        case .desktop: return "desktopcomputer"
        case .network: return "network"
        }
    }
}

/// Name, icon and pin a device keeps between launches.
struct DeviceProfile: Codable, Hashable {
    var name: String?
    var icon: DeviceIcon = .auto
    var pinned = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        icon = (try? c.decodeIfPresent(DeviceIcon.self, forKey: .icon)) ?? .auto
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
    }
}

struct SidebarDevice: Identifiable, Hashable {
    var id: String { key }
    var key: String
    var name: String
    var detail: String
    var symbol: String
    var icon: DeviceIcon
    var pinned: Bool
    var count: Int
    var last: Date
    var hosts: [SidebarLeaf]
}

enum CategoryFilter: String, CaseIterable, Identifiable {
    case all = "All", json = "JSON", form = "Form", xml = "XML", js = "JS", css = "CSS", graphql = "GraphQL",
         document = "Document", image = "Image", media = "Media", websocket = "WebSocket", errors = "Errors"
    var id: String { rawValue }

    func matches(_ r: FlowRow) -> Bool {
        switch self {
        case .all: return true
        case .json: return r.category == .json
        case .form: return r.category == .form
        case .xml: return r.category == .xml
        case .js: return r.category == .js
        case .css: return r.category == .css
        case .graphql: return r.category == .graphql
        case .document: return r.category == .document
        case .image: return r.category == .image
        case .media: return r.category == .media || r.category == .font
        case .websocket: return r.isWebSocket
        case .errors: return r.isFailed || r.statusCode >= 400
        }
    }
}

enum StatusFilter: String, CaseIterable, Identifiable {
    case all = "Any Status", ok = "2xx", redirect = "3xx", client = "4xx", server = "5xx"
    var id: String { rawValue }
    func matches(_ code: Int) -> Bool {
        switch self {
        case .all: return true
        case .ok: return (200..<300).contains(code)
        case .redirect: return (300..<400).contains(code)
        case .client: return (400..<500).contains(code)
        case .server: return code >= 500
        }
    }
}

struct PendingBreakpoint: Identifiable {
    let event: BreakpointEvent
    let continuation: CheckedContinuation<BreakpointDecision, Never>
    var id: UUID { event.id }
}

struct ComparePair: Identifiable {
    let a: Int
    let b: Int
    var id: String { "\(a)-\(b)" }
}

struct Toast: Identifiable, Equatable {
    let id = UUID()
    var text: String
    var symbol: String = "checkmark.circle.fill"
}

/// Collects flow updates from the proxy threads; the UI drains it a few times per second.
final class FlowBuffer: FlowSink, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [Int: FlowData] = [:]
    func emit(_ event: FlowEvent) {
        guard case .updated(let f) = event else { return }
        lock.withLock { pending[f.id] = f }
    }
    func drain() -> [FlowData] {
        lock.withLock {
            if pending.isEmpty { return [] }
            let out = pending.values.sorted { $0.id < $1.id }
            pending.removeAll(keepingCapacity: true)
            return out
        }
    }
}

/// Host patterns ("*.example.com" or an exact name) prepared once for checking many hosts.
struct HostSet {
    private var exact = Set<String>()
    private var bases = Set<String>()

    init(_ patterns: [String]) {
        for raw in patterns {
            let p = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if p.hasPrefix("*.") { bases.insert(String(p.dropFirst(2))) } else if !p.isEmpty { exact.insert(p) }
        }
    }

    func contains(_ host: String) -> Bool {
        var rest = Substring(host.lowercased())
        if exact.contains(String(rest)) { return true }
        // a.b.example.com, b.example.com, example.com, com
        while true {
            if bases.contains(String(rest)) { return true }
            guard let dot = rest.firstIndex(of: ".") else { return false }
            rest = rest[rest.index(after: dot)...]
        }
    }
}

@MainActor
@Observable
final class AppModel {
    // The watchdog copy of Snifix must not start a proxy, so it is checked before anything else
    static let shared: AppModel = {
        Watchdog.runIfRequested()
        ScriptWorker.runIfRequested()
        return AppModel()
    }()

    /// SNIFIX_HOME points a test copy at its own folder (debug builds only).
    static var testHome: String? {
        #if DEBUG
        return ProcessInfo.processInfo.environment["SNIFIX_HOME"]
        #else
        return nil
        #endif
    }

    let supportDirectory: URL
    let ca: CertificateAuthority
    let engine: ProxyEngine
    private let buffer = FlowBuffer()
    private let systemProxy: SystemProxy
    let android = AndroidBridge()

    // Proxy state
    var proxyError: String?
    var systemProxyEnabled = false
    var systemProxySwitching = false
    var recording = true {
        didSet { engine.recording = recording; if recording != oldValue { log.write(recording ? "Recording on" : "Recording off") } }
    }
    var caTrustedOnMac = false
    var iPhonesOnUSB: [String] = []
    var androidDevices: [AndroidDevice] = []
    var localAddress = NetworkInfo.primaryAddress() ?? "127.0.0.1"

    // Flows
    private(set) var rows: [FlowRow] = []
    @ObservationIgnored private var rowIndex: [Int: Int] = [:]
    /// Running totals behind the sidebar, kept up to date row by row.
    @ObservationIgnored private var totals: [String: DeviceTotals] = [:]
    private(set) var flows: [Int: FlowData] = [:]
    /// Body bytes held by each flow and in total, for the memory limit.
    @ObservationIgnored private var bodyBytes: [Int: Int] = [:]
    @ObservationIgnored private var storedBodyBytes = 0
    private(set) var visibleRows: [FlowRow] = []
    var selection: Set<Int> = [] { didSet { if selection.count == 1 { focusedID = selection.first } } }
    var focusedID: Int?

    // Filters
    var search = "" { didSet { refreshVisible() } }
    /// Search also looks inside request and response bodies (and highlights matches there).
    var searchBodies = false { didSet { if !searchBodies { dropBodyTexts() }; refreshVisible() } }
    var starredOnly = false { didSet { refreshVisible() } }
    /// Two requests picked for Compare, and the request whose note is being edited.
    var comparePair: ComparePair?
    var noteEditingID: Int?
    /// Hides analytics, Apple and similar background domains from the list.
    var hideNoise = UserDefaults.standard.bool(forKey: "hideNoise") {
        didSet { UserDefaults.standard.set(hideNoise, forKey: "hideNoise"); refreshVisible() }
    }
    var noiseHosts: [String] = UserDefaults.standard.stringArray(forKey: "noiseHosts") ?? AppModel.defaultNoise {
        didSet { UserDefaults.standard.set(noiseHosts, forKey: "noiseHosts"); refreshVisible() }
    }
    static let defaultNoise = [
        "*.apple.com", "*.icloud.com", "*.mzstatic.com", "*.google-analytics.com", "*.googletagmanager.com",
        "app-measurement.com", "*.app-measurement.com", "*.crashlytics.com", "firebaselogging-pa.googleapis.com",
        "*.doubleclick.net", "*.facebook.com", "*.appsflyer.com", "*.appsflyersdk.com", "*.adjust.com",
        "mc.yandex.ru", "*.appmetrica.yandex.net", "*.amplitude.com", "*.mixpanel.com", "*.sentry.io",
        "*.branch.io", "*.onesignal.com",
    ]
    /// Decoded, lowercased bodies for body search, built on first use.
    @ObservationIgnored private var bodyTextCache: [Int: String] = [:]
    @ObservationIgnored private var bodyTextBytes = 0
    /// The cache is emptied past this size; the texts are decoded again when needed.
    private static let bodyTextLimit = 128 * 1_048_576
    /// Check Responses: flag requests whose answer looks wrong (error fields, 4xx/5xx/999, broken JSON).
    var checkResponses = UserDefaults.standard.bool(forKey: "checkResponses") {
        didSet { UserDefaults.standard.set(checkResponses, forKey: "checkResponses") }
    }
    // Not observed: it is filled while the list draws, and each write would redraw every row
    @ObservationIgnored private var problemCache: [Int: String?] = [:]
    /// Feature flag: Copy for Jira hides card numbers and phones (on unless switched off in Settings).
    var maskInJira = UserDefaults.standard.object(forKey: "maskInJira") as? Bool ?? true {
        didSet { UserDefaults.standard.set(maskInJira, forKey: "maskInJira") }
    }
    var category: CategoryFilter = .all { didSet { refreshVisible() } }
    var statusFilter: StatusFilter = .all { didSet { refreshVisible() } }
    var sidebar: SidebarItem? = .all { didSet { refreshVisible() } }
    var sortOrder: [KeyPathComparator<FlowRow>] = [KeyPathComparator(\FlowRow.id, order: .reverse)] { didSet { refreshVisible() } }
    var pinnedHosts: [String] = [] { didSet { savePins(); refreshVisible() } }

    // Sidebar summaries
    private(set) var deviceTree: [SidebarDevice] = []
    var sidebarSort: SidebarSort = SidebarSort(rawValue: UserDefaults.standard.string(forKey: "sidebarSort") ?? "") ?? .name {
        didSet { UserDefaults.standard.set(sidebarSort.rawValue, forKey: "sidebarSort"); rebuildSummaries() }
    }

    var settings: ProxySettings {
        didSet {
            engine.settings = settings; save(settings, "settings.json"); updatePAC(); enforceBodyLimit()
            // Mac capture turned off in Settings: the Mac's network settings go back at once
            if !settings.macCapture && systemProxyEnabled { setSystemProxy(false) }
        }
    }
    private let pacFlag = Flag()
    /// Encrypted log of what Snifix did (Help → Show Log). Only counts and kinds, never traffic, addresses or names.
    let log: AppLog
    @ObservationIgnored private var traffic = TrafficCount()
    var rules: RulesDocument { didSet { engine.rules = rules; scheduleRulesSave() } }

    /// Devices that refuse the Snifix certificate everywhere: address → "iPhone" / "Android" / nil.
    var untrustedDevices: [String: String] = [:]
    /// Devices on the network that tried to use the proxy and wait for an answer: address → "iPhone" / "Android" / nil.
    var accessRequests: [String: String] = [:]
    /// Devices that asked while five banners were already shown; each one gets a banner when a place frees up.
    private(set) var waitingAccess: [(address: String, name: String)] = []
    var deviceProfiles: [String: DeviceProfile] = [:] {
        didSet { save(deviceProfiles, "devices.json"); rebuildSummaries() }
    }
    var showDonate = false
    var breakpoints: [PendingBreakpoint] = []
    var scriptLog: [String] = []
    var toast: Toast?
    @ObservationIgnored private var rulesSaveTask: Task<Void, Never>?
    @ObservationIgnored private var tick = 0

    private init() {
        let fm = FileManager.default
        supportDirectory = Self.testHome.map { URL(fileURLWithPath: $0) }
            ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Snifix")
        try? fm.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        let testCopy = Self.testHome != nil
        ca = Self.loadCertificateAuthority(directory: supportDirectory, testCopy: testCopy)
        log = AppLog(directory: testCopy ? supportDirectory.appendingPathComponent("Logs")
                        : fm.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/Snifix"), key: ca.logKey)
        let loadedSettings = Self.load(ProxySettings.self, "settings.json", in: supportDirectory) ?? ProxySettings()
        let loadedRules = Self.load(RulesDocument.self, "rules.json", in: supportDirectory) ?? RulesDocument()
        settings = loadedSettings
        rules = loadedRules
        engine = ProxyEngine(ca: ca, sink: buffer, rules: loadedRules, settings: loadedSettings)
        systemProxy = SystemProxy(directory: supportDirectory)
        if let pins = Self.load([String: [String]].self, "pins.json", in: supportDirectory) {
            pinnedHosts = pins["hosts"] ?? []
        }
        caTrustedOnMac = CertificateTrust.isTrusted(ca.certificateDER)
        deviceProfiles = Self.load([String: DeviceProfile].self, "devices.json", in: supportDirectory) ?? [:]

        engine.onAccessRequest = { [weak self] address, device in
            Task { @MainActor in
                guard let self else { return }
                self.log.write("A device asks for access")
                // At most a few banners: a device with many addresses must not flood the window.
                // The rest wait in line and are counted in a separate bar, so no request goes unseen.
                guard self.accessRequests[address] == nil, !self.waitingAccess.contains(where: { $0.address == address }) else { return }
                if self.accessRequests.count < 5 {
                    withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) { self.accessRequests[address] = device ?? "Device" }
                } else if self.waitingAccess.count < 200 {
                    self.waitingAccess.append((address, device ?? "Device"))
                } else {
                    // The line is full: the device is asked about again on a later request
                    self.engine.forgetClient(address)
                }
                // The Dock icon keeps bouncing until Snifix is opened and the window is answered
                NSApp.requestUserAttention(.criticalRequest)
            }
        }
        engine.onUntrustedClient = { [weak self] address, hint in
            Task { @MainActor in
                guard let self else { return }
                self.log.write("A device does not trust the certificate")
                withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) {
                    self.untrustedDevices[address] = hint ?? (address == "127.0.0.1" ? "Mac" : "Device")
                }
                NSApp.requestUserAttention(.informationalRequest)
            }
        }
        engine.onTrustedClient = { [weak self] address in
            Task { @MainActor in
                guard let self else { return }
                self.log.write("A device trusts the certificate now")
                let name = self.untrustedDevices[address] ?? "Device"
                withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) { _ = self.untrustedDevices.removeValue(forKey: address) }
                self.showToast("\(name) trusts the certificate — HTTPS is decrypted", symbol: "checkmark.seal.fill")
            }
        }
        let pac = pacFlag
        engine.pacEnabled = { pac.value }
        updatePAC()
        engine.breakpointHandler = { [weak self] event in
            await withCheckedContinuation { continuation in
                Task { @MainActor in
                    guard let self else { continuation.resume(returning: .abort); return }
                    self.breakpoints.append(PendingBreakpoint(event: event, continuation: continuation))
                    NSApp.requestUserAttention(.informationalRequest)
                    BreakpointWindowOpener.open?()
                }
            }
        }
        Task { [weak self] in
            await self?.engine.scripts.setLogHandler { line in
                Task { @MainActor in
                    guard let model = self else { return }
                    model.scriptLog.append(line)
                    if model.scriptLog.count > 500 { model.scriptLog.removeFirst(model.scriptLog.count - 500) }
                }
            }
        }
        start()
    }

    // MARK: - Lifecycle

    func start() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        log.write("Snifix \(version) started, \(ProcessInfo.processInfo.operatingSystemVersionString), \(rules.rules.count) rules")
        if log.previousRunCrashed { log.write("The previous run did not quit normally") }
        WindowLog.start(log)
        systemProxy.recoverIfNeeded()
        do {
            try engine.start()
            proxyError = nil
            log.write("Proxy started on port \(settings.port)")
        } catch {
            log.write("ERROR: proxy did not start on port \(settings.port): \(error)")
            proxyError = "Port \(settings.port) is in use. Quit the other proxy (e.g. Proxyman) or change the port in Settings."
        }
        // Without a trusted certificate every HTTPS site on the Mac would break, so wait for it
        if proxyError == nil && settings.macCapture && settings.enableSystemProxyOnLaunch && caTrustedOnMac { setSystemProxy(true) }
        // The tolerances let macOS wake the processor for several timers at once
        Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.drain() }
        }.tolerance = 0.03
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollDevices() }
        }.tolerance = 0.4
        pollDevices()
    }

    func restartProxy() {
        engine.stop()
        do {
            try engine.start()
            proxyError = nil
            if systemProxyEnabled { setSystemProxy(true) }
            log.write("Proxy restarted on port \(settings.port)")
            showToast("Proxy restarted on port \(settings.port)")
        } catch {
            log.write("ERROR: proxy did not restart on port \(settings.port): \(error)")
            proxyError = "Port \(settings.port) is in use."
        }
    }

    func shutdown() {
        if systemProxyEnabled { systemProxy.disable() }
        for d in androidDevices where d.proxied { android.disconnect(d.serial, port: settings.port) }
        engine.stop()
        for b in breakpoints { b.continuation.resume(returning: .abort) }
        breakpoints.removeAll()
        flushRulesSave()
        writeTraffic()
        log.write("Proxy stopped")
        log.finish()
    }

    /// Switches the Mac's proxy in the background; the button shows the new state right away.
    private var watchdog: Process?

    func setSystemProxy(_ on: Bool) {
        log.write(on ? "Mac proxy on" : "Mac proxy off")
        if on { startWatchdog() }
        let proxy = systemProxy
        let port = settings.port
        withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) {
            systemProxyEnabled = on
            systemProxySwitching = true
        }
        Task.detached {
            if on { proxy.enable(port: port) } else { proxy.disable() }
            await MainActor.run { [weak self] in
                withAnimation(.easeOut(duration: 0.25)) { self?.systemProxySwitching = false }
                self?.showToast(on ? "Mac traffic goes through Snifix" : "Mac traffic goes direct",
                                symbol: on ? "macbook.and.iphone" : "macbook")
            }
        }
    }

    // MARK: - Flows

    private func drain() {
        let updates = buffer.drain()
        tick += 1
        if tick % 67 == 0 { writeTraffic() }
        guard !updates.isEmpty else { return }
        var changed: [FlowRow] = []
        changed.reserveCapacity(updates.count)
        var summariesChanged = false
        for update in updates {
            // The engine knows nothing of stars and notes: keep the user's
            var f = update
            if f.starred == nil { f.starred = flows[f.id]?.starred }
            if f.note == nil { f.note = flows[f.id]?.note }
            if case .failed(let message) = f.state, message == Delivery.appStoppedWaiting,
               flows[f.id].map({ if case .failed = $0.state { return false } else { return true } }) ?? true {
                showToast("The app stopped waiting and did not get the response — see the request in the list",
                          symbol: "exclamationmark.triangle.fill")
            }
            count(f, before: flows[f.id])
            store(f)
            let row = FlowRow(f)
            if let i = rowIndex[f.id] {
                let old = rows[i]
                if old.host != row.host || old.deviceKey != row.deviceKey || old.deviceName != row.deviceName {
                    totals[old.deviceKey]?.remove(old)
                    totals[row.deviceKey, default: DeviceTotals()].add(row)
                    summariesChanged = true
                }
                rows[i] = row
            } else {
                rowIndex[f.id] = rows.count
                rows.append(row)
                totals[row.deviceKey, default: DeviceTotals()].add(row)
                summariesChanged = true
            }
            changed.append(row)
        }
        let trimmed = rows.count > settings.maxFlows
        // A full list gives up 5% at once: removing a few old rows on every update meant going over all of it each time
        if trimmed { trim(to: settings.maxFlows - settings.maxFlows / 20) }
        enforceBodyLimit()
        if summariesChanged { publishSummaries() }
        if trimmed { refreshVisible() } else { updateVisible(changed) }
    }

    /// Traffic goes into the log as totals for about 10 seconds: no line per request and nothing about what was in them.
    private struct TrafficCount {
        var requests = 0, failed = 0, rules: [String: Int] = [:]
    }

    private func count(_ f: FlowData, before: FlowData?) {
        if before == nil { traffic.requests += 1 }
        if case .failed = f.state {
            if case .failed = before?.state {} else { traffic.failed += 1 }
        }
        for name in f.matchedRules.dropFirst(before?.matchedRules.count ?? 0) {
            // "Name · response 2 of 3" is a Map Local sequence
            let kind = rules.rules.first { name == $0.name || name.hasPrefix($0.name + " · response ") }?.kind.rawValue ?? "other"
            traffic.rules[kind, default: 0] += 1
        }
    }

    private func writeTraffic() {
        guard traffic.requests > 0 || traffic.failed > 0 || !traffic.rules.isEmpty else { return }
        var line = "Traffic: \(traffic.requests) new requests, \(traffic.failed) failed, \(rows.count) in the list"
        if !traffic.rules.isEmpty {
            line += "; rules: " + traffic.rules.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        }
        log.write(line)
        traffic = TrafficCount()
    }

    private func trim(to count: Int) {
        let drop = rows.count - count
        for r in rows.prefix(drop) {
            forget(r.id)
            totals[r.deviceKey]?.remove(r)
        }
        rows.removeFirst(drop)
        reindex()
    }

    private func store(_ f: FlowData) {
        dropBodyText(f.id)
        problemCache[f.id] = nil
        let size = f.request.body.count + (f.response?.body.count ?? 0) + f.webSocketMessages.reduce(0) { $0 + $1.payload.count }
        storedBodyBytes += size - (bodyBytes.updateValue(size, forKey: f.id) ?? 0)
        flows[f.id] = f
    }

    private func forget(_ id: Int) {
        dropBodyText(id)
        problemCache[id] = nil
        flows.removeValue(forKey: id)
        storedBodyBytes -= bodyBytes.removeValue(forKey: id) ?? 0
    }

    /// Above the memory limit, bodies of the oldest finished requests are removed until 90% of it is left.
    /// Headers, status, timing and the sizes in the list stay; the selected request is never touched.
    /// Request bodies up to 1 MB go only if removing everything else was not enough,
    /// so Repeat and Edit & Send keep working for almost every request.
    private func enforceBodyLimit() {
        let limit = max(settings.bodyMemoryMB, 64) * 1_048_576
        guard storedBodyBytes > limit else { return }
        let target = limit / 10 * 9
        let keep = selection.union(focusedID.map { [$0] } ?? [])
        for keptRequest in [1_048_576, 0] {
            for r in rows where storedBodyBytes > target {
                guard !keep.contains(r.id), (bodyBytes[r.id] ?? 0) > 0, var f = flows[r.id] else { continue }
                switch f.state {
                case .completed, .failed: break
                default: guard f.completedAt != nil else { continue }
                }
                var changed = false
                if f.request.body.count > keptRequest {
                    f.request.body = Data()
                    f.requestBodyDropped = true
                    changed = true
                }
                if let body = f.response?.body, !body.isEmpty {
                    f.response?.body = Data()
                    f.bodiesDropped = true
                    changed = true
                }
                for i in f.webSocketMessages.indices where !f.webSocketMessages[i].payload.isEmpty {
                    f.webSocketMessages[i].droppedSize = f.webSocketMessages[i].payload.count
                    f.webSocketMessages[i].payload = Data()
                    f.bodiesDropped = true
                    changed = true
                }
                if changed { store(f) }
            }
        }
    }

    private func reindex() {
        rowIndex.removeAll(keepingCapacity: true)
        for (i, r) in rows.enumerated() { rowIndex[r.id] = i }
    }

    /// Requests per device and domain.
    private struct DeviceTotals {
        var count = 0
        var last = Date.distantPast
        var names: [String: Int] = [:]
        var hosts: [String: (Int, Date)] = [:]

        mutating func add(_ r: FlowRow) {
            count += 1
            last = max(last, r.startedAt)
            names[r.deviceName, default: 0] += 1
            let h = hosts[r.host] ?? (0, .distantPast)
            hosts[r.host] = (h.0 + 1, max(h.1, r.startedAt))
        }

        mutating func remove(_ r: FlowRow) {
            count -= 1
            if let n = names[r.deviceName] { names[r.deviceName] = n > 1 ? n - 1 : nil }
            if let h = hosts[r.host] { hosts[r.host] = h.0 > 1 ? (h.0 - 1, h.1) : nil }
        }
    }

    /// Counts everything again; used when many rows change at once.
    private func rebuildSummaries() {
        totals.removeAll(keepingCapacity: true)
        for r in rows { totals[r.deviceKey, default: DeviceTotals()].add(r) }
        publishSummaries()
    }

    private func publishSummaries() {
        let android = androidDevices.filter(\.proxied)
        let leaves = { (m: [String: (Int, Date)]) in self.sorted(m.map { SidebarLeaf(name: $0.key, count: $0.value.0, last: $0.value.1) }) }
        var tree: [SidebarDevice] = totals.filter { $0.value.count > 0 }.map { key, d in
            // Name devices by what most of their requests say (User-Agent), plus the address
            let name = d.names.filter { $0.key != "Device" }.max { $0.value < $1.value }?.key ?? d.names.keys.first ?? "Device"
            let label: String
            let detail: String
            if key == "Mac" { label = "This Mac"; detail = "" }
            else if key == "USB" { label = android.count == 1 ? android[0].model : "Android"; detail = "USB" }
            else { label = name == "Mac" ? "Mac" : name; detail = key }
            let profile = deviceProfiles[key] ?? DeviceProfile()
            return SidebarDevice(key: key, name: profile.name ?? label, detail: detail, symbol: Self.deviceSymbol(key: key, name: name),
                                 icon: profile.icon, pinned: profile.pinned,
                                 count: d.count, last: d.last, hosts: leaves(d.hosts))
        }
        // Pinned devices first, then the Mac, then the rest
        tree.sort { a, b in
            if a.pinned != b.pinned { return a.pinned }
            if (a.key == "Mac") != (b.key == "Mac") { return a.key == "Mac" }
            switch sidebarSort {
            case .name: return a.name.localizedStandardCompare(b.name) == .orderedAscending
            case .count: return a.count > b.count
            case .recent: return a.last > b.last
            }
        }
        if tree != deviceTree { deviceTree = tree }
    }

    private func sorted(_ list: [SidebarLeaf]) -> [SidebarLeaf] {
        switch sidebarSort {
        case .name: return list.map { (Self.hostSortKey($0.name), $0) }.sorted { $0.0 < $1.0 }.map(\.1)
        case .count: return list.sorted { $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name }
        case .recent: return list.sorted { $0.last > $1.last }
        }
    }

    /// Hosts of one site stay together: "api.octo.uz" sorts as "octo.uz.api".
    private static func hostSortKey(_ host: String) -> String {
        host.lowercased().split(separator: ".").reversed().joined(separator: ".")
    }

    static func deviceSymbol(key: String, name: String) -> String {
        if key == "Mac" { return "macbook" }
        if key == "USB" || name.contains("Android") { return "candybarphone" }
        if name.contains("iPad") { return "ipad" }
        if name.contains("iPhone") { return "iphone" }
        return "network"
    }

    /// The filters as they are now, with the parts that do not depend on the row worked out once.
    private struct RowFilter {
        let terms: [String]
        let noise: HostSet?
        let pinned: Set<String>
    }

    private func currentFilter() -> RowFilter {
        RowFilter(terms: search.lowercased().split(separator: " ").map(String.init),
                  noise: hideNoise ? HostSet(noiseHosts) : nil, pinned: Set(pinnedHosts))
    }

    private func shows(_ r: FlowRow, _ filter: RowFilter) -> Bool {
        switch sidebar ?? .all {
        case .all: break
        case .pinned: if !filter.pinned.contains(r.host) { return false }
        case .device(let d): if r.deviceKey != d { return false }
        case .deviceHost(let d, let h): if r.deviceKey != d || r.host != h { return false }
        case .host(let h): if r.host != h { return false }
        }
        if !category.matches(r) { return false }
        if statusFilter != .all && !statusFilter.matches(r.statusCode) { return false }
        if starredOnly && !r.starred { return false }
        if let noise = filter.noise, noise.contains(r.host) { return false }
        if filter.terms.isEmpty || filter.terms.allSatisfy({ r.searchText.contains($0) }) { return true }
        guard searchBodies else { return false }
        let body = bodyText(r.id)
        return filter.terms.allSatisfy { body.contains($0) }
    }

    private static let newestFirst = [KeyPathComparator(\FlowRow.id, order: .reverse)]

    func refreshVisible() {
        let filter = currentFilter()
        var out = rows.filter { shows($0, filter) }
        if sortOrder == Self.newestFirst { out.sort { $0.id > $1.id } } else { out.sort(using: sortOrder) }
        visibleRows = out
    }

    /// New and changed rows only: in the usual order (newest first) the rest of the list stays as it is.
    private func updateVisible(_ changed: [FlowRow]) {
        guard sortOrder == Self.newestFirst else { refreshVisible(); return }
        let filter = currentFilter()
        var out = visibleRows
        var added: [FlowRow] = []
        var touched = false
        for r in changed {
            // Position of the row, or where it would go (ids go down)
            var low = 0, high = out.count
            while low < high {
                let mid = (low + high) / 2
                if out[mid].id > r.id { low = mid + 1 } else { high = mid }
            }
            let present = low < out.count && out[low].id == r.id
            switch (present, shows(r, filter)) {
            case (true, true): if out[low] != r { out[low] = r; touched = true }
            case (true, false): out.remove(at: low); touched = true
            case (false, true): if low == 0 { added.append(r) } else { out.insert(r, at: low) }; touched = true
            case (false, false): break
            }
        }
        guard touched else { return }
        if !added.isEmpty { out.insert(contentsOf: added.sorted { $0.id > $1.id }, at: 0) }
        visibleRows = out
    }

    func clear() {
        rows.removeAll()
        rowIndex.removeAll()
        flows.removeAll()
        dropBodyTexts()
        problemCache.removeAll()
        bodyBytes.removeAll()
        storedBodyBytes = 0
        selection.removeAll()
        focusedID = nil
        rebuildSummaries()
        refreshVisible()
    }

    private func bodyText(_ id: Int) -> String {
        if let t = bodyTextCache[id] { return t }
        guard let f = flows[id] else { return "" }
        func text(_ data: Data, _ headers: [HTTPHeader]) -> String {
            String(decoding: BodyCodec.decoded(data, headers: headers).prefix(2_000_000), as: UTF8.self)
        }
        var t = text(f.request.body, f.request.headers)
        if let r = f.response { t += "\n" + text(r.body, r.headers) }
        t = t.lowercased()
        if bodyTextBytes > Self.bodyTextLimit { dropBodyTexts() }
        bodyTextCache[id] = t
        bodyTextBytes += t.utf8.count
        return t
    }

    private func dropBodyText(_ id: Int) {
        if let t = bodyTextCache.removeValue(forKey: id) { bodyTextBytes -= t.utf8.count }
    }

    private func dropBodyTexts() {
        bodyTextCache.removeAll()
        bodyTextBytes = 0
    }

    func hideDomain(_ host: String) {
        if !noiseHosts.contains(host) { noiseHosts.append(host) }
        hideNoise = true
        showToast("\(host) is hidden · Settings → List to bring it back", symbol: "eye.slash.fill")
    }

    /// Why this response looks wrong, if it does (cached until the flow changes).
    func problem(_ id: Int) -> String? {
        if let cached = problemCache[id] { return cached }
        let found = flows[id].flatMap(ResponseCheck.problem)
        problemCache[id] = found
        return found
    }

    // MARK: - Jira and Postix

    func copyForJira(_ flow: FlowData) {
        copy(JiraReport.text(flow, mask: maskInJira),
             note: maskInJira ? "Copied for Jira · cards and phones masked" : "Copied for Jira")
    }

    /// Opens the request as a new Postix tab (postix://curl link); Postix does not send it by itself.
    func openInPostix(_ flow: FlowData) {
        let curl = Export.curl(flow.request)
        let encoded = Data(curl.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.umid.postix") != nil,
              encoded.count < 2_000_000, let url = URL(string: "postix://curl?c=" + encoded) else {
            copy(curl, note: "Postix isn't installed — cURL copied")
            return
        }
        NSWorkspace.shared.open(url)
        showToast("Opened in Postix — press Send there", symbol: "paperplane.fill")
    }

    // MARK: - Stars and notes

    func toggleStar(_ ids: Set<Int>) {
        let on = !ids.allSatisfy { flows[$0]?.starred == true }
        for id in ids { change(id) { $0.starred = on } }
    }

    func setNote(_ id: Int, _ text: String) {
        change(id) { $0.note = text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private func change(_ id: Int, _ edit: (inout FlowData) -> Void) {
        guard var f = flows[id] else { return }
        edit(&f)
        flows[id] = f
        if let i = rowIndex[id] { rows[i] = FlowRow(f) }
        refreshVisible()
    }

    // MARK: - Scenarios

    var scenarios: [RuleGroup] { rules.groups.filter { $0.scenario == true } }
    var activeScenario: RuleGroup? { scenarios.first { $0.enabled } }

    /// Switches one scenario on and the other scenarios off; nil switches them all off.
    func activateScenario(_ id: UUID?) {
        var doc = rules
        for i in doc.groups.indices where doc.groups[i].scenario == true { doc.groups[i].enabled = doc.groups[i].id == id }
        rules = doc
        flushRulesSave()
        let name = doc.groups.first { $0.id == id }?.name
        showToast(name.map { "Scenario “\($0)” is on" } ?? "No scenario", symbol: "theatermasks.fill")
    }

    func setScenario(_ groupID: UUID, _ on: Bool) {
        guard let i = rules.groups.firstIndex(where: { $0.id == groupID }) else { return }
        rules.groups[i].scenario = on ? true : nil
    }

    /// Map Local for this request: the 1st call gets 500, the next ones the response it had.
    func makeSequenceRule(from flow: FlowData) -> Rule {
        var rule = makeRule(kind: .mapLocal, from: flow)
        rule.name = "Sequence · \(rule.name)"
        rule.matcher.methods = [flow.request.method]
        let real = rule.mapLocal
        rule.mapLocal.statusCode = 500
        rule.mapLocal.body = #"{"error":"Internal Server Error"}"#
        rule.mapLocal.next = [real]
        return rule
    }

    /// The response of this request as a mock inside a scenario (switched on with it).
    func addMock(from flow: FlowData, to groupID: UUID) {
        var rule = makeRule(kind: .mapLocal, from: flow)
        rule.matcher.methods = [flow.request.method]
        rule.groupID = groupID
        addRule(rule)
        flushRulesSave()
        let name = rules.groups.first { $0.id == groupID }?.name ?? "scenario"
        showToast("Mock added to “\(name)” — edit it in Rules", symbol: "theatermasks.fill")
    }

    /// A new, empty scenario group (off until chosen).
    func newScenario() -> UUID {
        var group = RuleGroup(name: "Scenario \(scenarios.count + 1)")
        group.scenario = true
        group.enabled = false
        rules.groups.append(group)
        return group.id
    }

    // MARK: - Simulate

    enum Simulation: CaseIterable, Identifiable {
        case unauthorized, forbidden, serverError, emptyList, slow1, slow3, slow10, timeout, drop
        var id: Self { self }
        var title: String {
            switch self {
            case .unauthorized: return "401 Unauthorized"
            case .forbidden: return "403 Forbidden"
            case .serverError: return "500 Server Error"
            case .emptyList: return "200 with an Empty List"
            case .slow1: return "Slow: 1 s"
            case .slow3: return "Slow: 3 s"
            case .slow10: return "Slow: 10 s"
            case .timeout: return "Timeout (no answer for 2 min)"
            case .drop: return "Drop Connection"
            }
        }
        var short: String {
            switch self {
            case .unauthorized: return "401"
            case .forbidden: return "403"
            case .serverError: return "500"
            case .emptyList: return "empty list"
            case .slow1: return "slow 1 s"
            case .slow3: return "slow 3 s"
            case .slow10: return "slow 10 s"
            case .timeout: return "timeout"
            case .drop: return "dropped connection"
            }
        }
    }

    private func simulationSuffix(_ flow: FlowData) -> String {
        "· \(flow.request.method) \(flow.request.host)\(flow.request.pathOnly)"
    }

    func isSimulating(_ flow: FlowData) -> Bool {
        let suffix = simulationSuffix(flow)
        return rules.rules.contains { $0.name.hasPrefix("Simulate ") && $0.name.hasSuffix(suffix) && $0.enabled }
    }

    /// One click: this request answers 401/500/…, comes slowly, times out or drops. One simulation per request.
    func simulate(_ s: Simulation, for flow: FlowData) {
        let r = flow.request
        let matcher = RuleMatcher(pattern: r.scheme + "://" + r.authority + r.pathOnly, includeSubpaths: false, methods: [r.method])
        let suffix = simulationSuffix(flow)
        var rule = Rule(name: "Simulate \(s.short) \(suffix)", kind: .mapLocal, matcher: matcher)
        switch s {
        case .unauthorized, .forbidden, .serverError, .emptyList:
            rule.mapLocal.statusCode = s == .unauthorized ? 401 : s == .forbidden ? 403 : s == .serverError ? 500 : 200
            rule.mapLocal.body = s == .emptyList ? "[]" : #"{"error":"\#(s.title.dropFirst(4))"}"#
        case .slow1, .slow3, .slow10, .timeout:
            rule.kind = .throttle
            rule.throttle.latencyMs = s == .slow1 ? 1_000 : s == .slow3 ? 3_000 : s == .slow10 ? 10_000 : 120_000
            rule.throttle.downloadKbps = 0
        case .drop:
            rule.kind = .block
            rule.blockMode = .dropConnection
        }
        var doc = rules
        doc.rules.removeAll { $0.name.hasPrefix("Simulate ") && $0.name.hasSuffix(suffix) }
        // First in the list, so it wins over other mocks of the same request
        doc.rules.insert(rule, at: 0)
        rules = doc
        flushRulesSave()
        showToast("\(r.method) \(r.pathOnly): \(s.short) · Stop it from the same menu", symbol: "wand.and.stars")
    }

    func stopSimulating(_ flow: FlowData) {
        let suffix = simulationSuffix(flow)
        rules.rules.removeAll { $0.name.hasPrefix("Simulate ") && $0.name.hasSuffix(suffix) }
        flushRulesSave()
        showToast("\(flow.request.pathOnly) answers normally again")
    }

    func remove(_ ids: Set<Int>) {
        rows.removeAll { ids.contains($0.id) }
        for id in ids { forget(id) }
        selection.subtract(ids)
        reindex()
        rebuildSummaries()
        refreshVisible()
    }

    var focusedFlow: FlowData? { focusedID.flatMap { flows[$0] } }

    func selectedFlows() -> [FlowData] {
        selection.compactMap { flows[$0] }.sorted { $0.id < $1.id }
    }

    func repeatRequest(_ flows: [FlowData]) {
        // Without its body the request would reach the server changed
        let list = flows.filter { $0.requestBodyDropped != true }
        if list.count < flows.count {
            showToast("Request body was not kept (memory limit) — not sent", symbol: "exclamationmark.triangle.fill")
        }
        guard !list.isEmpty else { return }
        let engine = self.engine
        for f in list { let request = f.request; Task.detached { await engine.replay(request) } }
        if list.count == flows.count { showToast("Request sent again", symbol: "arrow.clockwise.circle.fill") }
    }

    // MARK: - Sessions

    /// Sessions hold tokens and personal data, so they can be saved with a password (AES-256-GCM).
    func saveSession(to url: URL, flows list: [FlowData], password: String?) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard var data = try? enc.encode(list) else { return }
        if let password, !password.isEmpty {
            guard let sealed = try? PasswordSeal.seal(data, password: password) else {
                showToast("Could not encrypt the session", symbol: "exclamationmark.triangle.fill")
                return
            }
            data = sealed
        }
        SecureFile.write(data, to: url)
        showToast(password?.isEmpty == false ? "Session saved with a password: \(list.count) requests" : "Session saved: \(list.count) requests",
                  symbol: password?.isEmpty == false ? "lock.fill" : "checkmark.circle.fill")
    }

    func openSession(_ url: URL, password: () -> String?) {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard var data = try? Data(contentsOf: url) else {
            showToast("Could not open the session file", symbol: "exclamationmark.triangle.fill")
            return
        }
        if PasswordSeal.isSealed(data) {
            guard let pw = password() else { return }
            guard let plain = try? PasswordSeal.open(data, password: pw) else {
                showToast("Wrong password", symbol: "lock.trianglebadge.exclamationmark.fill")
                return
            }
            data = plain
        }
        guard let list = try? dec.decode([FlowData].self, from: data) else {
            showToast("Could not open the session file", symbol: "exclamationmark.triangle.fill")
            return
        }
        recording = false
        clear()
        for f in list {
            store(f)
            rowIndex[f.id] = rows.count
            rows.append(FlowRow(f))
        }
        enforceBodyLimit()
        rebuildSummaries()
        refreshVisible()
        showToast("Opened \(list.count) requests · recording paused")
    }

    // MARK: - Rules

    func addRule(_ rule: Rule) {
        rules.rules.append(rule)
    }

    func makeRule(kind: RuleKind, from flow: FlowData) -> Rule {
        let r = flow.request
        var pattern = r.scheme + "://" + r.authority + r.pathOnly
        if kind == .mapRemote || kind == .block { pattern = r.scheme + "://" + r.authority + "/*" }
        var rule = Rule(name: "\(r.method) \(r.host)\(r.pathOnly)", kind: kind,
                        matcher: RuleMatcher(pattern: pattern, includeSubpaths: false))
        if kind == .mapLocal, let res = flow.response {
            rule.mapLocal.statusCode = res.statusCode
            rule.mapLocal.headers = res.headers.filter {
                !["content-length", "content-encoding", "transfer-encoding", "connection", "date"].contains($0.name.lowercased())
            }
            let body = BodyCodec.decoded(res.body, headers: res.headers)
            rule.mapLocal.body = String(data: body, encoding: .utf8).map(JSONPretty.format) ?? ""
        }
        if kind == .mapRemote { rule.mapRemote.host = r.host }
        return rule
    }

    private func scheduleRulesSave() {
        rulesSaveTask?.cancel()
        rulesSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.flushRulesSave()
        }
    }

    func flushRulesSave() { save(rules, "rules.json") }

    // MARK: - Devices

    private func pollDevices() {
        let android = self.android
        let port = settings.port
        let auto = settings.androidAutoConnect && proxyError == nil
        let known = Set(androidDevices.filter(\.proxied).map(\.serial))
        Task.detached {
            let iphones = AppleUSB.connectedDevices()
            var list = android.devices()
            for i in list.indices where list[i].state == "device" {
                if known.contains(list[i].serial) {
                    list[i].proxied = true
                } else if auto {
                    list[i].proxied = android.connect(list[i].serial, port: port)
                }
            }
            let newlyConnected = list.filter { $0.proxied && !known.contains($0.serial) }
            let found = list
            let address = NetworkInfo.primaryAddress() ?? "127.0.0.1"
            await MainActor.run { [weak self] in
                guard let self else { return }
                if iphones != self.iPhonesOnUSB {
                    self.log.write("iPhones on USB: \(iphones.count)")
                    if !iphones.isEmpty && self.iPhonesOnUSB.isEmpty && self.settings.iPhoneMode == .usbOnly {
                        self.showToast("\(iphones[0]) connected — capturing", symbol: "iphone")
                    } else if iphones.isEmpty && self.settings.iPhoneMode == .usbOnly {
                        self.showToast("iPhone disconnected — traffic goes direct", symbol: "iphone.slash")
                    }
                    self.iPhonesOnUSB = iphones
                    self.updatePAC()
                }
                if !newlyConnected.isEmpty { self.log.write("Android over USB connected: \(newlyConnected.count)") }
                for d in newlyConnected { self.showToast("\(d.model): traffic goes over USB", symbol: "cable.connector") }
                // Only real changes are written: each write redraws every view that shows them
                if self.androidDevices != found {
                    self.androidDevices = found
                    self.publishSummaries()
                }
                if self.localAddress != address { self.localAddress = address }
            }
        }
    }

    func disconnectAndroid(_ device: AndroidDevice) {
        android.disconnect(device.serial, port: settings.port)
        if let i = androidDevices.firstIndex(of: device) { androidDevices[i].proxied = false }
        var s = settings
        s.androidAutoConnect = false
        settings = s
        showToast("\(device.model): proxy off")
    }

    func connectAndroid(_ device: AndroidDevice) {
        let ok = android.connect(device.serial, port: settings.port)
        if let i = androidDevices.firstIndex(of: device) { androidDevices[i].proxied = ok }
        showToast(ok ? "\(device.model): connected over USB" : "Could not set the proxy on \(device.model)",
                  symbol: ok ? "cable.connector" : "exclamationmark.triangle.fill")
    }

    func trustCertificateOnMac() {
        let der = ca.certificateDER
        Task.detached {
            let error = CertificateTrust.installAndTrust(der)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.caTrustedOnMac = CertificateTrust.isTrusted(der)
                if self.caTrustedOnMac && !self.systemProxyEnabled && self.settings.macCapture && self.settings.enableSystemProxyOnLaunch {
                    self.setSystemProxy(true)
                }
                self.showToast(error ?? "Certificate installed and trusted",
                                symbol: error == nil ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
            }
        }
    }

    var certificatePageURL: String { "http://\(localAddress):\(settings.port)/" }
    /// By Bonjour name: keeps working when the Mac gets another IP address.
    var pacURL: String { "http://\(NetworkInfo.bonjourName()):\(settings.port)/proxy.pac" }
    var pacURLByIP: String { "http://\(localAddress):\(settings.port)/proxy.pac" }

    func updateDevice(_ key: String, _ change: (inout DeviceProfile) -> Void) {
        var p = deviceProfiles[key] ?? DeviceProfile()
        change(&p)
        withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
            deviceProfiles[key] = p == DeviceProfile() ? nil : p
        }
    }

    func allowDevice(_ address: String) {
        log.write("Device allowed")
        var s = settings
        if !s.approvedClients.contains(address) { s.approvedClients.append(address) }
        s.approvedAt[address] = Date()
        settings = s
        engine.forgetClient(address)
        withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) { _ = accessRequests.removeValue(forKey: address) }
        promoteWaitingAccess()
        showToast("\(address) may use Snifix — open the app on the device again", symbol: "checkmark.shield.fill")
    }

    func denyDevice(_ address: String) {
        log.write("Device denied")
        engine.denyClient(address)
        withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) { _ = accessRequests.removeValue(forKey: address) }
        promoteWaitingAccess()
        showToast("\(address) is not allowed until Snifix restarts", symbol: "hand.raised.fill")
    }

    /// Refuses every device still waiting in line (the five banners stay to be answered one by one).
    /// Refuses every device that asked except `address` (the one on screen).
    func denyOtherDevices(than address: String) {
        let others = accessRequests.keys.filter { $0 != address } + waitingAccess.map(\.address)
        for a in others { engine.denyClient(a) }
        withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) {
            for a in others { accessRequests.removeValue(forKey: a) }
            waitingAccess.removeAll()
        }
        showToast("\(others.count) other devices are not allowed until Snifix restarts", symbol: "hand.raised.fill")
    }

    private func promoteWaitingAccess() {
        guard accessRequests.count < 5, !waitingAccess.isEmpty else { return }
        let next = waitingAccess.removeFirst()
        withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) { accessRequests[next.address] = next.name }
    }

    func removeApprovedDevice(_ address: String) {
        var s = settings
        s.approvedClients.removeAll { $0 == address }
        s.approvedAt[address] = nil
        settings = s
        engine.forgetClient(address)
    }

    /// A second copy of Snifix waits for this one to exit and puts the network settings back
    /// if it died without doing it (crash, kill -9).
    private func startWatchdog() {
        guard watchdog?.isRunning != true, let exe = Bundle.main.executableURL else { return }
        let p = Process()
        p.executableURL = exe
        p.arguments = ["--watchdog", String(getpid()), supportDirectory.path]
        try? p.run()
        watchdog = p
    }

    /// Takes Snifix out of the system: trust, keys and certificate files, then quits.
    func removeCertificate() {
        let alert = NSAlert()
        alert.messageText = "Remove the Snifix certificate and keys?"
        alert.informativeText = "This Mac stops trusting Snifix and the key is deleted, as before uninstalling the app. Remove the Snifix CA profile from your phones yourself. Snifix quits; the next start makes a new certificate."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Remove and Quit")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        log.destroy()
        if systemProxyEnabled { systemProxy.disable() }
        CertificateTrust.remove(ca.certificateDER)
        KeychainKeyProtector().delete()
        for name in ["snifix-ca.pem", "snifix-ca-key.sealed", "snifix-ca-key.pem"] {
            try? FileManager.default.removeItem(at: supportDirectory.appendingPathComponent(name))
        }
        NSApp.terminate(nil)
    }

    /// A new CA and key, e.g. after the old key might have been copied (it used to be a plain file, backups keep it).
    func replaceCertificate() {
        let alert = NSAlert()
        alert.messageText = "Replace the Snifix certificate?"
        alert.informativeText = "Snifix makes a new certificate and key and restarts. Every iPhone, Android and this Mac must then install and trust the new certificate again; the old one stops working. Remove the old Snifix CA profile from your phones."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Replace and Restart")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if systemProxyEnabled { systemProxy.disable() }
        CertificateTrust.remove(ca.certificateDER)
        KeychainKeyProtector().delete()
        for name in ["snifix-ca.pem", "snifix-ca-key.sealed", "snifix-ca-key.pem"] {
            try? FileManager.default.removeItem(at: supportDirectory.appendingPathComponent(name))
        }
        log.destroy()
        // Start a fresh copy once this one has quit, so the new CA is created on launch
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? relaunch.run()
        NSApp.terminate(nil)
    }

    /// The CA key is encrypted with a key from the Keychain. If macOS does not give it out, Snifix must not
    /// quietly make a new CA (every phone would stop trusting it), so it asks to try again.
    private static func loadCertificateAuthority(directory: URL, testCopy: Bool) -> CertificateAuthority {
        while true {
            do {
                return try CertificateAuthority(directory: directory, name: testCopy ? "Snifix Test CA (not for phones)" : nil,
                                                protector: testCopy ? nil : KeychainKeyProtector())
            } catch {
                let alert = NSAlert()
                alert.messageText = "Snifix cannot unlock its certificate key"
                alert.informativeText = "The key is encrypted and its password is in your Keychain. Click Try Again and choose Always Allow when macOS asks.\n\n\(error)"
                alert.addButton(withTitle: "Try Again")
                alert.addButton(withTitle: "Quit")
                if alert.runModal() != .alertFirstButtonReturn { exit(1) }
            }
        }
    }

    func retryTrust(_ address: String) {
        engine.clearAutoBypass(client: address)
        withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) { _ = untrustedDevices.removeValue(forKey: address) }
        showToast("Retrying — open the app on the phone", symbol: "arrow.clockwise.circle.fill")
    }

    // MARK: - Misc

    func showToast(_ text: String, symbol: String = "checkmark.circle.fill") {
        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { toast = Toast(text: text, symbol: symbol) }
        let id = toast?.id
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if self.toast?.id == id { withAnimation(.easeOut(duration: 0.3)) { self.toast = nil } }
        }
    }

    /// Copied text stays on this Mac: requests carry tokens, they must not travel to other devices with Universal Clipboard.
    /// Intercepted data stays on this Mac (no Universal Clipboard); `toOtherDevices` is for harmless text
    /// meant for a phone, such as the proxy address.
    func copy(_ text: String, note: String = "Copied", toOtherDevices: Bool = false) {
        NSPasteboard.general.prepareForNewContents(with: toOtherDevices ? [] : .currentHostOnly)
        NSPasteboard.general.setString(text, forType: .string)
        showToast(note, symbol: "doc.on.doc.fill")
    }

    /// Whether the PAC file sends phones through Snifix right now (read from proxy threads).
    private func updatePAC() {
        switch settings.iPhoneMode {
        case .always: pacFlag.value = true
        case .usbOnly: pacFlag.value = !iPhonesOnUSB.isEmpty
        case .off: pacFlag.value = false
        }
    }

    private func savePins() { save(["hosts": pinnedHosts], "pins.json") }

    private func save<T: Encodable>(_ value: T, _ name: String) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? enc.encode(value) else { return }
        // Mocks may hold real answers: only this user reads them, wherever the folder's own permissions end up
        let url = supportDirectory.appendingPathComponent(name)
        SecureFile.replace(url, with: data)
    }

    private static func load<T: Decodable>(_ type: T.Type, _ name: String, in dir: URL) -> T? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

/// Set by the app scene so the model can bring up the breakpoint window.
@MainActor
enum BreakpointWindowOpener {
    static var open: (() -> Void)?
    static var openWindow: ((String) -> Void)?
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Files with intercepted data (sessions, HAR, bodies) are readable by this user only.
enum SecureFile {
    /// Private from its first byte, and swapped in whole: a crash midway leaves the old file.
    static func replace(_ url: URL, with data: Data) {
        let fm = FileManager.default
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        if rename(temp.path, url.path) != 0 { try? fm.removeItem(at: temp) }
    }

    static func write(_ data: Data, to url: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        try? data.write(to: url)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// `Snifix --watchdog <pid> <folder>`: waits until that Snifix exits, then restores the proxy settings
/// it left behind (the backup file exists only while Snifix's proxy is switched on).
enum Watchdog {
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--watchdog"), args.count > i + 2, let pid = pid_t(args[i + 1]) else { return }
        let folder = URL(fileURLWithPath: args[i + 2])
        while kill(pid, 0) == 0 { Thread.sleep(forTimeInterval: 2) }
        SystemProxy(directory: folder).recoverIfNeeded(ownedBy: pid)
        exit(0)
    }
}
